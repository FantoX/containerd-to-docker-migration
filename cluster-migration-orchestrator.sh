#!/bin/bash

#===============================================================================
# Cluster-Wide Runtime Migration Orchestrator
# This script orchestrates the migration across all nodes in the cluster
#===============================================================================

set -e

# Color codes for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

# Configuration
MIGRATION_DIR="/var/lib/k8s-migration"
LOG_FILE="${MIGRATION_DIR}/cluster-migration.log"
MIGRATION_SCRIPT="migrate-containerd-to-docker.sh"

# Function to print colored messages
print_message() {
    echo -e "${2}[$(date '+%Y-%m-%d %H:%M:%S')] $1${NC}" | tee -a "${LOG_FILE}"
}

# Function to check prerequisites
check_prerequisites() {
    print_message "Checking prerequisites..." "$GREEN"
    
    # Check if kubectl is available
    if ! command -v kubectl &> /dev/null; then
        print_message "kubectl is not installed" "$RED"
        exit 1
    fi
    
    # Check if we have cluster access
    if ! kubectl cluster-info &> /dev/null; then
        print_message "Cannot access Kubernetes cluster" "$RED"
        exit 1
    fi
    
    # Check if migration script exists
    if [ ! -f "$MIGRATION_SCRIPT" ]; then
        print_message "Migration script not found: $MIGRATION_SCRIPT" "$RED"
        exit 1
    fi
    
    print_message "Prerequisites check passed" "$GREEN"
}

# Function to get all nodes
get_nodes() {
    kubectl get nodes -o json | jq -r '.items[].metadata.name'
}

# Function to get node runtime
get_node_runtime() {
    local node=$1
    kubectl get node "$node" -o jsonpath='{.status.nodeInfo.containerRuntimeVersion}'
}

# Function to check node status
check_node_status() {
    local node=$1
    kubectl get node "$node" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}'
}

# Function to create migration status report
create_status_report() {
    print_message "Creating cluster status report..." "$GREEN"
    
    echo "=== Cluster Migration Status Report ===" > "${MIGRATION_DIR}/status-report.txt"
    echo "Generated: $(date)" >> "${MIGRATION_DIR}/status-report.txt"
    echo "" >> "${MIGRATION_DIR}/status-report.txt"
    
    for node in $(get_nodes); do
        local runtime=$(get_node_runtime "$node")
        local status=$(check_node_status "$node")
        echo "Node: $node" >> "${MIGRATION_DIR}/status-report.txt"
        echo "  Runtime: $runtime" >> "${MIGRATION_DIR}/status-report.txt"
        echo "  Status: $status" >> "${MIGRATION_DIR}/status-report.txt"
        echo "" >> "${MIGRATION_DIR}/status-report.txt"
    done
    
    print_message "Status report created: ${MIGRATION_DIR}/status-report.txt" "$GREEN"
}

# Function to backup cluster state
backup_cluster_state() {
    print_message "Backing up cluster state..." "$GREEN"
    
    local backup_dir="${MIGRATION_DIR}/cluster-backup-$(date +%Y%m%d-%H%M%S)"
    mkdir -p "$backup_dir"
    
    # Backup all deployments
    kubectl get deployments --all-namespaces -o yaml > "$backup_dir/deployments.yaml"
    
    # Backup all services
    kubectl get services --all-namespaces -o yaml > "$backup_dir/services.yaml"
    
    # Backup all configmaps
    kubectl get configmaps --all-namespaces -o yaml > "$backup_dir/configmaps.yaml"
    
    # Backup all secrets
    kubectl get secrets --all-namespaces -o yaml > "$backup_dir/secrets.yaml"
    
    # Backup all persistent volumes
    kubectl get pv -o yaml > "$backup_dir/persistentvolumes.yaml"
    kubectl get pvc --all-namespaces -o yaml > "$backup_dir/persistentvolumeclaims.yaml"
    
    print_message "Cluster state backed up to: $backup_dir" "$GREEN"
}

# Function to distribute migration script
distribute_migration_script() {
    print_message "Distributing migration script to all nodes..." "$GREEN"
    
    for node in $(get_nodes); do
        print_message "Copying script to node: $node" "$YELLOW"
        
        # Create a temporary pod to copy the script
        kubectl run temp-copy-pod-$node \
            --image=busybox \
            --restart=Never \
            --overrides='{
                "spec": {
                    "nodeSelector": {
                        "kubernetes.io/hostname": "'$node'"
                    },
                    "hostPID": true,
                    "hostNetwork": true,
                    "containers": [{
                        "name": "temp-copy",
                        "image": "busybox",
                        "command": ["sleep", "3600"],
                        "volumeMounts": [{
                            "name": "host-root",
                            "mountPath": "/host"
                        }],
                        "securityContext": {
                            "privileged": true
                        }
                    }],
                    "volumes": [{
                        "name": "host-root",
                        "hostPath": {
                            "path": "/"
                        }
                    }]
                }
            }'
        
        # Wait for pod to be ready
        kubectl wait --for=condition=Ready pod/temp-copy-pod-$node --timeout=60s
        
        # Copy script to the pod and then to host
        kubectl cp "$MIGRATION_SCRIPT" temp-copy-pod-$node:/tmp/migrate.sh
        kubectl exec temp-copy-pod-$node -- cp /tmp/migrate.sh /host/root/migrate.sh
        kubectl exec temp-copy-pod-$node -- chmod +x /host/root/migrate.sh
        
        # Delete temporary pod
        kubectl delete pod temp-copy-pod-$node --force --grace-period=0
        
        print_message "Script copied to node: $node" "$GREEN"
    done
}

# Function to migrate a single node
migrate_node() {
    local node=$1
    print_message "Starting migration on node: $node" "$BLUE"
    
    # Check current runtime
    local runtime=$(get_node_runtime "$node")
    if echo "$runtime" | grep -q "docker"; then
        print_message "Node $node already using Docker. Skipping." "$YELLOW"
        return 0
    fi
    
    # Execute migration script on the node
    print_message "Executing migration on node: $node" "$GREEN"
    
    # Create a privileged pod to run the migration
    kubectl apply -f - <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: migration-pod-$node
  namespace: kube-system
spec:
  nodeSelector:
    kubernetes.io/hostname: $node
  hostPID: true
  hostNetwork: true
  containers:
  - name: migration
    image: ubuntu:22.04
    command: ["/bin/bash", "-c"]
    args:
      - |
        apt-get update && apt-get install -y jq curl
        /host/root/migrate.sh
    volumeMounts:
    - name: host-root
      mountPath: /host
    securityContext:
      privileged: true
  volumes:
  - name: host-root
    hostPath:
      path: /
  restartPolicy: Never
EOF
    
    # Wait for migration to complete
    print_message "Waiting for migration to complete on node: $node" "$YELLOW"
    kubectl wait --for=condition=Completed pod/migration-pod-$node -n kube-system --timeout=1800s
    
    # Get logs
    kubectl logs migration-pod-$node -n kube-system > "${MIGRATION_DIR}/migration-$node.log"
    
    # Delete migration pod
    kubectl delete pod migration-pod-$node -n kube-system --force --grace-period=0
    
    # Verify node is ready
    local max_wait=300
    local wait_time=0
    while [ $wait_time -lt $max_wait ]; do
        if [ "$(check_node_status "$node")" == "True" ]; then
            print_message "Node $node is ready" "$GREEN"
            break
        fi
        sleep 10
        wait_time=$((wait_time + 10))
    done
    
    # Verify runtime change
    runtime=$(get_node_runtime "$node")
    if echo "$runtime" | grep -q "docker"; then
        print_message "✓ Node $node successfully migrated to Docker" "$GREEN"
    else
        print_message "✗ Node $node migration failed" "$RED"
        return 1
    fi
}

# Function to migrate control plane nodes
migrate_control_plane() {
    print_message "Migrating control plane nodes..." "$BLUE"
    
    local control_plane_nodes=$(kubectl get nodes -l node-role.kubernetes.io/control-plane -o json | jq -r '.items[].metadata.name')
    
    for node in $control_plane_nodes; do
        migrate_node "$node"
        
        # Wait between control plane nodes
        print_message "Waiting 60 seconds before next control plane node..." "$YELLOW"
        sleep 60
    done
}

# Function to migrate worker nodes
migrate_worker_nodes() {
    print_message "Migrating worker nodes..." "$BLUE"
    
    local worker_nodes=$(kubectl get nodes -l '!node-role.kubernetes.io/control-plane' -o json | jq -r '.items[].metadata.name')
    
    # Migrate workers in batches
    local batch_size=2
    local nodes_array=($worker_nodes)
    local total_nodes=${#nodes_array[@]}
    
    for ((i=0; i<$total_nodes; i+=batch_size)); do
        local batch_end=$((i + batch_size))
        if [ $batch_end -gt $total_nodes ]; then
            batch_end=$total_nodes
        fi
        
        print_message "Migrating batch: nodes $((i+1)) to $batch_end of $total_nodes" "$BLUE"
        
        # Start migrations in parallel for this batch
        local pids=()
        for ((j=i; j<batch_end; j++)); do
            migrate_node "${nodes_array[$j]}" &
            pids+=($!)
        done
        
        # Wait for batch to complete
        for pid in "${pids[@]}"; do
            wait $pid
        done
        
        print_message "Batch migration completed. Waiting 30 seconds before next batch..." "$YELLOW"
        sleep 30
    done
}

# Function to verify cluster health
verify_cluster_health() {
    print_message "Verifying cluster health..." "$GREEN"
    
    # Check all nodes are ready
    local not_ready_nodes=$(kubectl get nodes --no-headers | grep -v " Ready " | wc -l)
    if [ "$not_ready_nodes" -eq 0 ]; then
        print_message "✓ All nodes are ready" "$GREEN"
    else
        print_message "✗ $not_ready_nodes nodes are not ready" "$RED"
    fi
    
    # Check all system pods are running
    local not_running_pods=$(kubectl get pods -n kube-system --no-headers | grep -v "Running\|Completed" | wc -l)
    if [ "$not_running_pods" -eq 0 ]; then
        print_message "✓ All system pods are running" "$GREEN"
    else
        print_message "✗ $not_running_pods system pods are not running" "$RED"
    fi
    
    # Check all nodes using Docker
    local containerd_nodes=$(kubectl get nodes -o wide | grep "containerd://" | wc -l)
    if [ "$containerd_nodes" -eq 0 ]; then
        print_message "✓ All nodes are using Docker runtime" "$GREEN"
    else
        print_message "✗ $containerd_nodes nodes still using containerd" "$RED"
    fi
    
    # Generate final report
    create_status_report
}

# Main execution
main() {
    print_message "=== Kubernetes Cluster Runtime Migration ===" "$BLUE"
    
    # Create migration directory
    mkdir -p "$MIGRATION_DIR"
    
    # Check prerequisites
    check_prerequisites
    
    # Create initial status report
    create_status_report
    
    # Backup cluster state
    backup_cluster_state
    
    # Ask for confirmation
    print_message "This will migrate all nodes from containerd to Docker runtime." "$YELLOW"
    print_message "Ensure you have reviewed the migration plan and have backups." "$YELLOW"
    read -p "Do you want to proceed? (yes/no): " confirm
    
    if [ "$confirm" != "yes" ]; then
        print_message "Migration cancelled" "$RED"
        exit 0
    fi
    
    # Distribute migration script to all nodes
    distribute_migration_script
    
    # Migrate control plane nodes first
    migrate_control_plane
    
    # Then migrate worker nodes
    migrate_worker_nodes
    
    # Verify cluster health
    verify_cluster_health
    
    print_message "=== Migration Complete ===" "$GREEN"
    print_message "Check ${MIGRATION_DIR} for logs and reports" "$GREEN"
}

# Run main function
main
