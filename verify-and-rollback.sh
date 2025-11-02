#!/bin/bash

#===============================================================================
# Migration Verification and Rollback Script
# This script verifies the Docker migration and provides rollback capability
#===============================================================================

set -e

# Color codes
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

# Configuration
VERIFICATION_LOG="/var/log/k8s-migration-verify.log"
TEST_NAMESPACE="runtime-test"

# Function to print colored messages
print_message() {
    echo -e "${2}[$(date '+%Y-%m-%d %H:%M:%S')] $1${NC}" | tee -a "${VERIFICATION_LOG}"
}

# Function to check Docker runtime
verify_docker_runtime() {
    print_message "Verifying Docker runtime..." "$GREEN"
    
    local node_name=$(hostname)
    local runtime_info=$(kubectl get node "$node_name" -o jsonpath='{.status.nodeInfo.containerRuntimeVersion}')
    
    if echo "$runtime_info" | grep -q "docker://"; then
        print_message "✓ Node is using Docker runtime: $runtime_info" "$GREEN"
        return 0
    else
        print_message "✗ Node is not using Docker runtime: $runtime_info" "$RED"
        return 1
    fi
}

# Function to verify Docker daemon
verify_docker_daemon() {
    print_message "Verifying Docker daemon..." "$GREEN"
    
    # Check if Docker service is running
    if systemctl is-active --quiet docker; then
        print_message "✓ Docker service is active" "$GREEN"
    else
        print_message "✗ Docker service is not active" "$RED"
        return 1
    fi
    
    # Check Docker version
    local docker_version=$(docker version --format '{{.Server.Version}}' 2>/dev/null)
    if [ -n "$docker_version" ]; then
        print_message "✓ Docker version: $docker_version" "$GREEN"
    else
        print_message "✗ Cannot get Docker version" "$RED"
        return 1
    fi
    
    # Check Docker info
    if docker info &>/dev/null; then
        print_message "✓ Docker daemon is responding" "$GREEN"
    else
        print_message "✗ Docker daemon is not responding" "$RED"
        return 1
    fi
}

# Function to verify images
verify_images() {
    print_message "Verifying container images..." "$GREEN"
    
    # Get list of required system images
    local required_images=(
        "kube-proxy"
        "kube-apiserver"
        "kube-controller-manager"
        "kube-scheduler"
        "coredns"
        "etcd"
        "pause"
    )
    
    local missing_images=0
    
    for image_pattern in "${required_images[@]}"; do
        if docker images | grep -q "$image_pattern"; then
            print_message "✓ Found image pattern: $image_pattern" "$GREEN"
        else
            print_message "⚠ Missing image pattern: $image_pattern" "$YELLOW"
            ((missing_images++))
        fi
    done
    
    # Count total images
    local total_images=$(docker images --format "{{.Repository}}:{{.Tag}}" | grep -v "<none>" | wc -l)
    print_message "Total Docker images: $total_images" "$BLUE"
    
    if [ $missing_images -gt 0 ]; then
        print_message "Warning: $missing_images image patterns not found" "$YELLOW"
        return 1
    fi
    
    return 0
}

# Function to verify kubelet
verify_kubelet() {
    print_message "Verifying kubelet..." "$GREEN"
    
    # Check kubelet service
    if systemctl is-active --quiet kubelet; then
        print_message "✓ Kubelet service is active" "$GREEN"
    else
        print_message "✗ Kubelet service is not active" "$RED"
        return 1
    fi
    
    # Check kubelet configuration
    if [ -f /var/lib/kubelet/config.yaml ]; then
        if grep -q "docker" /var/lib/kubelet/config.yaml; then
            print_message "✓ Kubelet config references Docker" "$GREEN"
        fi
    fi
    
    # Check node status in cluster
    local node_name=$(hostname)
    local node_status=$(kubectl get node "$node_name" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}')
    
    if [ "$node_status" == "True" ]; then
        print_message "✓ Node is Ready in cluster" "$GREEN"
    else
        print_message "✗ Node is not Ready in cluster" "$RED"
        return 1
    fi
}

# Function to run test pod
run_test_pod() {
    print_message "Running test pod with Docker runtime..." "$GREEN"
    
    # Create test namespace
    kubectl create namespace "$TEST_NAMESPACE" 2>/dev/null || true
    
    # Create test pod
    cat <<EOF | kubectl apply -f -
apiVersion: v1
kind: Pod
metadata:
  name: docker-test-pod
  namespace: $TEST_NAMESPACE
spec:
  nodeSelector:
    kubernetes.io/hostname: $(hostname)
  containers:
  - name: test
    image: busybox:latest
    command: ["sh", "-c", "echo 'Docker runtime test successful' && sleep 30"]
  restartPolicy: Never
EOF
    
    # Wait for pod to be ready
    print_message "Waiting for test pod to start..." "$YELLOW"
    if kubectl wait --for=condition=Ready pod/docker-test-pod -n "$TEST_NAMESPACE" --timeout=60s; then
        print_message "✓ Test pod started successfully" "$GREEN"
        
        # Get pod logs
        kubectl logs docker-test-pod -n "$TEST_NAMESPACE"
        
        # Check container runtime
        local container_runtime=$(kubectl get pod docker-test-pod -n "$TEST_NAMESPACE" -o jsonpath='{.status.containerStatuses[0].containerID}')
        if echo "$container_runtime" | grep -q "docker://"; then
            print_message "✓ Pod is running with Docker runtime" "$GREEN"
        else
            print_message "✗ Pod is not using Docker runtime: $container_runtime" "$RED"
        fi
        
        # Clean up test pod
        kubectl delete pod docker-test-pod -n "$TEST_NAMESPACE" --force --grace-period=0
    else
        print_message "✗ Test pod failed to start" "$RED"
        return 1
    fi
}

# Function to check for issues
check_for_issues() {
    print_message "Checking for common issues..." "$GREEN"
    
    local issues_found=0
    
    # Check for containerd conflicts
    if systemctl is-active --quiet containerd; then
        print_message "⚠ Warning: containerd is still running" "$YELLOW"
        ((issues_found++))
    fi
    
    # Check for duplicate container runtimes
    if [ -S /run/containerd/containerd.sock ] && [ -S /var/run/docker.sock ]; then
        print_message "⚠ Warning: Both containerd and Docker sockets exist" "$YELLOW"
        ((issues_found++))
    fi
    
    # Check disk space
    local disk_usage=$(df /var/lib/docker | awk 'NR==2 {print $5}' | sed 's/%//')
    if [ "$disk_usage" -gt 80 ]; then
        print_message "⚠ Warning: Docker directory disk usage is high: ${disk_usage}%" "$YELLOW"
        ((issues_found++))
    fi
    
    # Check for failed pods
    local failed_pods=$(kubectl get pods --all-namespaces | grep -E "Error|CrashLoopBackOff|ImagePullBackOff" | wc -l)
    if [ "$failed_pods" -gt 0 ]; then
        print_message "⚠ Warning: $failed_pods pods in error state" "$YELLOW"
        ((issues_found++))
    fi
    
    if [ $issues_found -eq 0 ]; then
        print_message "✓ No issues found" "$GREEN"
    else
        print_message "Found $issues_found potential issues" "$YELLOW"
    fi
    
    return $issues_found
}

# Function to generate detailed report
generate_report() {
    print_message "Generating verification report..." "$GREEN"
    
    local report_file="/var/log/k8s-migration-report-$(date +%Y%m%d-%H%M%S).txt"
    
    {
        echo "==================================="
        echo "Migration Verification Report"
        echo "Generated: $(date)"
        echo "Node: $(hostname)"
        echo "==================================="
        echo
        
        echo "RUNTIME INFORMATION:"
        kubectl get node "$(hostname)" -o wide
        echo
        
        echo "DOCKER INFORMATION:"
        docker version
        echo
        docker info
        echo
        
        echo "DOCKER IMAGES:"
        docker images
        echo
        
        echo "KUBELET STATUS:"
        systemctl status kubelet --no-pager
        echo
        
        echo "RUNNING CONTAINERS:"
        docker ps
        echo
        
        echo "SYSTEM PODS:"
        kubectl get pods -n kube-system -o wide | grep "$(hostname)"
        echo
        
        echo "NODE CONDITIONS:"
        kubectl describe node "$(hostname)" | grep -A 10 "Conditions:"
        echo
        
    } > "$report_file"
    
    print_message "Report saved to: $report_file" "$GREEN"
}

# Function to perform rollback
perform_rollback() {
    print_message "PERFORMING ROLLBACK TO CONTAINERD..." "$RED"
    
    # Find backup directory
    local backup_dir=$(ls -td /var/backups/k8s-migration-* 2>/dev/null | head -1)
    
    if [ -z "$backup_dir" ]; then
        print_message "No backup found. Cannot rollback." "$RED"
        return 1
    fi
    
    print_message "Using backup from: $backup_dir" "$YELLOW"
    
    # Stop Docker
    print_message "Stopping Docker..." "$YELLOW"
    systemctl stop docker
    systemctl disable docker
    
    # Restore kubelet configuration
    if [ -f "$backup_dir/kubelet-config.yaml.backup" ]; then
        cp "$backup_dir/kubelet-config.yaml.backup" /var/lib/kubelet/config.yaml
    fi
    
    if [ -f "$backup_dir/10-kubeadm.conf.backup" ]; then
        cp "$backup_dir/10-kubeadm.conf.backup" /etc/systemd/system/kubelet.service.d/10-kubeadm.conf
    fi
    
    if [ -f "$backup_dir/kubeadm-flags.env.backup" ]; then
        cp "$backup_dir/kubeadm-flags.env.backup" /var/lib/kubelet/kubeadm-flags.env
    fi
    
    # Start containerd
    print_message "Starting containerd..." "$YELLOW"
    systemctl start containerd
    systemctl enable containerd
    
    # Import images back to containerd if needed
    if [ -d "$backup_dir/exported-images" ]; then
        print_message "Importing images back to containerd..." "$YELLOW"
        for image_file in "$backup_dir/exported-images"/*.tar; do
            if [ -f "$image_file" ]; then
                ctr -n k8s.io images import "$image_file"
            fi
        done
    fi
    
    # Restart kubelet
    print_message "Restarting kubelet..." "$YELLOW"
    systemctl daemon-reload
    systemctl restart kubelet
    
    # Wait for node to be ready
    sleep 30
    
    # Verify rollback
    local runtime_info=$(kubectl get node "$(hostname)" -o jsonpath='{.status.nodeInfo.containerRuntimeVersion}')
    if echo "$runtime_info" | grep -q "containerd://"; then
        print_message "✓ Rollback successful. Node is using containerd." "$GREEN"
    else
        print_message "✗ Rollback may have failed. Current runtime: $runtime_info" "$RED"
    fi
}

# Main verification function
run_verification() {
    print_message "=== Docker Migration Verification ===" "$BLUE"
    
    local verification_passed=true
    
    # Run all verification checks
    verify_docker_runtime || verification_passed=false
    verify_docker_daemon || verification_passed=false
    verify_images || verification_passed=false
    verify_kubelet || verification_passed=false
    run_test_pod || verification_passed=false
    check_for_issues
    
    # Generate report
    generate_report
    
    if [ "$verification_passed" = true ]; then
        print_message "=== VERIFICATION PASSED ===" "$GREEN"
        print_message "Docker runtime migration is successful!" "$GREEN"
        return 0
    else
        print_message "=== VERIFICATION FAILED ===" "$RED"
        print_message "Some checks failed. Review the log for details." "$RED"
        return 1
    fi
}

# Main execution
main() {
    # Parse command line arguments
    case "$1" in
        verify)
            run_verification
            ;;
        rollback)
            print_message "WARNING: This will rollback to containerd runtime!" "$RED"
            read -p "Are you sure you want to rollback? (yes/no): " confirm
            if [ "$confirm" == "yes" ]; then
                perform_rollback
            else
                print_message "Rollback cancelled" "$YELLOW"
            fi
            ;;
        *)
            print_message "Usage: $0 {verify|rollback}" "$YELLOW"
            print_message "  verify   - Run verification checks" "$NC"
            print_message "  rollback - Rollback to containerd runtime" "$NC"
            exit 1
            ;;
    esac
}

# Run main function
main "$@"
