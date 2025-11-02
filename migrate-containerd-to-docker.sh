#!/bin/bash

#===============================================================================
# Kubernetes Runtime Migration: containerd to Docker
# This script migrates a Kubernetes cluster from containerd to Docker runtime
# while preserving existing container images
#===============================================================================

set -e

# Color codes for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m' # No Color

# Configuration variables
BACKUP_DIR="/var/backups/k8s-migration-$(date +%Y%m%d-%H%M%S)"
IMAGE_EXPORT_DIR="${BACKUP_DIR}/exported-images"
OFFLINE_PACKAGES_DIR="${BACKUP_DIR}/offline-packages"
LOG_FILE="${BACKUP_DIR}/migration.log"
DOCKER_VERSION="24.0.7"  # Specify Docker version for consistency

# Function to print colored messages
print_message() {
    echo -e "${2}[$(date '+%Y-%m-%d %H:%M:%S')] $1${NC}"
    if [ -f "${LOG_FILE}" ]; then
        echo -e "${2}[$(date '+%Y-%m-%d %H:%M:%S')] $1${NC}" >> "${LOG_FILE}"
    fi
}

# Function to check if running as root
check_root() {
    if [[ $EUID -ne 0 ]]; then
        print_message "This script must be run as root" "$RED"
        exit 1
    fi
}

# Function to create backup directories
create_backup_dirs() {
    print_message "Creating backup directories..." "$GREEN"
    mkdir -p "${BACKUP_DIR}"
    mkdir -p "${IMAGE_EXPORT_DIR}"
    mkdir -p "${OFFLINE_PACKAGES_DIR}"
    touch "${LOG_FILE}"
}

# Function to detect OS
detect_os() {
    if [ -f /etc/os-release ]; then
        . /etc/os-release
        OS=$ID
        OS_VERSION=$VERSION_ID
    else
        print_message "Cannot detect OS" "$RED"
        exit 1
    fi
    print_message "Detected OS: $OS $OS_VERSION" "$GREEN"
}

# Function to check current container runtime
check_current_runtime() {
    print_message "Checking current container runtime..." "$YELLOW"
    
    # Check if kubectl is available
    if ! command -v kubectl &> /dev/null; then
        print_message "kubectl not found. Checking local runtime only..." "$YELLOW"
        
        # Check local runtime via crictl or systemctl
        if systemctl is-active --quiet containerd; then
            print_message "Current runtime: containerd (detected via systemctl)" "$GREEN"
            CURRENT_RUNTIME="containerd"
        elif systemctl is-active --quiet docker; then
            print_message "Current runtime: docker (detected via systemctl)" "$YELLOW"
            print_message "Docker is already installed. Continuing with migration..." "$YELLOW"
            CURRENT_RUNTIME="docker"
        else
            print_message "Cannot detect runtime via systemctl" "$RED"
            exit 1
        fi
    else
        # Use kubectl to check runtime
        if kubectl get nodes -o wide 2>/dev/null | grep -q "$(hostname)"; then
            if kubectl get nodes -o wide 2>/dev/null | grep "$(hostname)" | grep -q "containerd://"; then
                print_message "Current runtime: containerd" "$GREEN"
                CURRENT_RUNTIME="containerd"
            elif kubectl get nodes -o wide 2>/dev/null | grep "$(hostname)" | grep -q "docker://"; then
                print_message "Current runtime: docker" "$YELLOW"
                print_message "Docker is already the runtime. Exiting." "$YELLOW"
                exit 0
            else
                print_message "Unknown runtime detected via kubectl" "$RED"
                exit 1
            fi
        else
            print_message "Cannot get node info via kubectl. Checking local runtime..." "$YELLOW"
            
            if systemctl is-active --quiet containerd; then
                print_message "Current runtime: containerd (detected locally)" "$GREEN"
                CURRENT_RUNTIME="containerd"
            else
                print_message "Cannot detect runtime" "$RED"
                exit 1
            fi
        fi
    fi
}

# Function to export containerd images
export_containerd_images() {
    print_message "Exporting containerd images..." "$GREEN"
    
    # Get list of images from containerd
    local image_list="${BACKUP_DIR}/containerd-images.txt"
    
    # Use crictl to list images
    if command -v crictl &> /dev/null; then
        crictl images -o json | jq -r '.images[].repoTags[]' | grep -v null > "$image_list"
    else
        # Fallback to ctr if crictl is not available
        ctr -n k8s.io images list -q > "$image_list"
    fi
    
    print_message "Found $(wc -l < "$image_list") images to export" "$GREEN"
    
    # Export each image
    while IFS= read -r image; do
        if [ -n "$image" ]; then
            print_message "Exporting image: $image" "$YELLOW"
            local image_file="${IMAGE_EXPORT_DIR}/$(echo "$image" | tr '/:' '_').tar"
            
            if command -v crictl &> /dev/null; then
                crictl pull "$image" 2>/dev/null || true
                ctr -n k8s.io images export "$image_file" "$image"
            else
                ctr -n k8s.io images export "$image_file" "$image"
            fi
        fi
    done < "$image_list"
    
    print_message "Image export completed" "$GREEN"
}

# Function to download Docker packages for offline installation
download_docker_packages() {
    print_message "Downloading Docker packages for offline installation..." "$GREEN"
    
    case "$OS" in
        ubuntu|debian)
            # Update package index
            apt-get update
            
            # Download Docker and dependencies
            apt-get download -o Dir::Cache::archives="${OFFLINE_PACKAGES_DIR}" \
                docker-ce \
                docker-ce-cli \
                containerd.io \
                docker-buildx-plugin \
                docker-compose-plugin
            
            # Download dependencies
            apt-cache depends docker-ce docker-ce-cli | \
                grep "Depends:" | \
                awk '{print $2}' | \
                xargs apt-get download -o Dir::Cache::archives="${OFFLINE_PACKAGES_DIR}"
            ;;
        
        rhel|centos|fedora)
            # Download Docker and dependencies
            yumdownloader --destdir="${OFFLINE_PACKAGES_DIR}" \
                docker-ce \
                docker-ce-cli \
                containerd.io \
                docker-buildx-plugin \
                docker-compose-plugin
            
            # Download dependencies
            yum deplist docker-ce docker-ce-cli | \
                grep "provider:" | \
                awk '{print $2}' | \
                sort -u | \
                xargs yumdownloader --destdir="${OFFLINE_PACKAGES_DIR}"
            ;;
    esac
    
    print_message "Docker packages downloaded to ${OFFLINE_PACKAGES_DIR}" "$GREEN"
}

# Function to install Docker
install_docker() {
    print_message "Installing Docker..." "$GREEN"
    
    # Check if we're in offline mode
    if [ "$1" == "offline" ]; then
        print_message "Installing Docker from offline packages..." "$YELLOW"
        
        case "$OS" in
            ubuntu|debian)
                dpkg -i "${OFFLINE_PACKAGES_DIR}"/*.deb
                ;;
            rhel|centos|fedora)
                rpm -ivh "${OFFLINE_PACKAGES_DIR}"/*.rpm
                ;;
        esac
    else
        # Online installation
        case "$OS" in
            ubuntu|debian)
                # Install prerequisites
                apt-get update
                apt-get install -y \
                    apt-transport-https \
                    ca-certificates \
                    curl \
                    gnupg \
                    lsb-release
                
                # Add Docker's official GPG key
                curl -fsSL https://download.docker.com/linux/$OS/gpg | gpg --dearmor -o /usr/share/keyrings/docker-archive-keyring.gpg
                
                # Set up the stable repository
                echo \
                    "deb [arch=$(dpkg --print-architecture) signed-by=/usr/share/keyrings/docker-archive-keyring.gpg] https://download.docker.com/linux/$OS \
                    $(lsb_release -cs) stable" | tee /etc/apt/sources.list.d/docker.list > /dev/null
                
                # Install Docker Engine
                apt-get update
                apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
                ;;
            
            rhel|centos|fedora)
                # Install prerequisites
                yum install -y yum-utils
                
                # Add Docker repository
                yum-config-manager --add-repo https://download.docker.com/linux/centos/docker-ce.repo
                
                # Install Docker Engine
                yum install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
                ;;
        esac
    fi
    
    # Start and enable Docker
    systemctl start docker
    systemctl enable docker
    
    print_message "Docker installed successfully" "$GREEN"
}

# Function to configure Docker daemon
configure_docker() {
    print_message "Configuring Docker daemon..." "$GREEN"
    
    # Create Docker daemon configuration
    cat > /etc/docker/daemon.json <<EOF
{
    "exec-opts": ["native.cgroupdriver=systemd"],
    "log-driver": "json-file",
    "log-opts": {
        "max-size": "100m"
    },
    "storage-driver": "overlay2",
    "insecure-registries": [],
    "registry-mirrors": []
}
EOF
    
    # Restart Docker
    systemctl daemon-reload
    systemctl restart docker
    
    print_message "Docker daemon configured" "$GREEN"
}

# Function to import images to Docker
import_docker_images() {
    print_message "Importing images to Docker..." "$GREEN"
    
    for image_file in "${IMAGE_EXPORT_DIR}"/*.tar; do
        if [ -f "$image_file" ]; then
            print_message "Importing: $(basename "$image_file")" "$YELLOW"
            docker load -i "$image_file"
        fi
    done
    
    print_message "Image import completed" "$GREEN"
}

# Function to update kubelet configuration
update_kubelet_config() {
    print_message "Updating kubelet configuration..." "$GREEN"
    
    # Backup current kubelet configuration
    cp /var/lib/kubelet/config.yaml "${BACKUP_DIR}/kubelet-config.yaml.backup"
    
    # Update kubelet arguments
    if [ -f /etc/systemd/system/kubelet.service.d/10-kubeadm.conf ]; then
        cp /etc/systemd/system/kubelet.service.d/10-kubeadm.conf "${BACKUP_DIR}/10-kubeadm.conf.backup"
        
        # Modify the service file to use Docker
        sed -i 's/--container-runtime=remote/--container-runtime=docker/g' /etc/systemd/system/kubelet.service.d/10-kubeadm.conf
        sed -i 's|--container-runtime-endpoint=unix:///run/containerd/containerd.sock||g' /etc/systemd/system/kubelet.service.d/10-kubeadm.conf
    fi
    
    # For newer versions, update the kubelet configuration file
    if [ -f /var/lib/kubelet/kubeadm-flags.env ]; then
        cp /var/lib/kubelet/kubeadm-flags.env "${BACKUP_DIR}/kubeadm-flags.env.backup"
        sed -i 's|--container-runtime-endpoint=unix:///run/containerd/containerd.sock||g' /var/lib/kubelet/kubeadm-flags.env
    fi
    
    print_message "Kubelet configuration updated" "$GREEN"
}

# Function to drain node
drain_node() {
    if ! command -v kubectl &> /dev/null; then
        print_message "kubectl not available, skipping node drain" "$YELLOW"
        return 0
    fi
    
    local node_name=$(hostname)
    print_message "Draining node $node_name..." "$YELLOW"
    
    if kubectl get nodes "$node_name" &>/dev/null; then
        kubectl drain "$node_name" --ignore-daemonsets --delete-emptydir-data --force || true
        print_message "Node drained" "$GREEN"
    else
        print_message "Node not found in cluster, skipping drain" "$YELLOW"
    fi
}

# Function to uncordon node
uncordon_node() {
    if ! command -v kubectl &> /dev/null; then
        print_message "kubectl not available, skipping node uncordon" "$YELLOW"
        return 0
    fi
    
    local node_name=$(hostname)
    print_message "Uncordoning node $node_name..." "$YELLOW"
    
    if kubectl get nodes "$node_name" &>/dev/null; then
        kubectl uncordon "$node_name"
        print_message "Node uncordoned" "$GREEN"
    else
        print_message "Node not found in cluster, skipping uncordon" "$YELLOW"
    fi
}

# Function to restart kubelet
restart_kubelet() {
    print_message "Restarting kubelet..." "$GREEN"
    
    systemctl daemon-reload
    systemctl restart kubelet
    
    # Wait for kubelet to be ready
    sleep 10
    
    # Check kubelet status
    if systemctl is-active --quiet kubelet; then
        print_message "Kubelet restarted successfully" "$GREEN"
    else
        print_message "Kubelet failed to start. Check logs with: journalctl -u kubelet -n 50" "$RED"
        exit 1
    fi
}

# Function to verify migration
verify_migration() {
    print_message "Verifying migration..." "$GREEN"
    
    # Check if Docker is running
    if systemctl is-active --quiet docker; then
        print_message "✓ Docker service is active" "$GREEN"
    else
        print_message "✗ Docker service is not active" "$RED"
        return 1
    fi
    
    # Check Docker images
    local docker_image_count=$(docker images --format "{{.Repository}}:{{.Tag}}" | grep -v "<none>" | wc -l)
    print_message "Docker has $docker_image_count images" "$GREEN"
    
    # If kubectl is available, check node status
    if command -v kubectl &> /dev/null; then
        # Check if node is using Docker runtime
        if kubectl get nodes -o wide 2>/dev/null | grep "$(hostname)" | grep -q "docker://"; then
            print_message "✓ Node is now using Docker runtime" "$GREEN"
        else
            print_message "⚠ Could not verify Docker runtime via kubectl" "$YELLOW"
        fi
        
        # Check node status
        if kubectl get nodes 2>/dev/null | grep "$(hostname)" | grep -q "Ready"; then
            print_message "✓ Node is Ready" "$GREEN"
        else
            print_message "⚠ Could not verify node status via kubectl" "$YELLOW"
        fi
    else
        print_message "kubectl not available, skipping cluster verification" "$YELLOW"
    fi
    
    print_message "Migration verification completed" "$GREEN"
}

# Function to stop containerd (optional)
stop_containerd() {
    print_message "Stopping containerd service..." "$YELLOW"
    
    systemctl stop containerd
    systemctl disable containerd
    
    print_message "Containerd stopped and disabled" "$GREEN"
}

# Function to create offline migration package
create_offline_package() {
    print_message "Creating offline migration package..." "$GREEN"
    
    local offline_package="${BACKUP_DIR}/offline-migration-package.tar.gz"
    
    # Copy this script to the backup directory
    cp "$0" "${BACKUP_DIR}/migrate-script.sh"
    
    # Create tarball
    tar -czf "$offline_package" -C "${BACKUP_DIR}" \
        exported-images \
        offline-packages \
        migrate-script.sh
    
    print_message "Offline package created: $offline_package" "$GREEN"
    print_message "Copy this package to air-gapped systems for migration" "$YELLOW"
}

# Main execution function
main() {
    # Parse command line arguments
    OFFLINE_MODE=false
    if [ "$1" == "--offline" ]; then
        OFFLINE_MODE=true
    fi
    
    # Pre-flight checks - create dirs first before any logging
    check_root
    create_backup_dirs
    
    # Now we can start logging
    print_message "Starting Kubernetes runtime migration from containerd to Docker" "$GREEN"
    
    if [ "$OFFLINE_MODE" == true ]; then
        print_message "Running in OFFLINE mode" "$YELLOW"
    fi
    
    detect_os
    
    if [ "$OFFLINE_MODE" == false ]; then
        check_current_runtime
        
        # Export existing containerd images
        export_containerd_images
        
        # Download packages for offline use
        download_docker_packages
        
        # Drain the node
        drain_node
        
        # Install and configure Docker
        install_docker
        configure_docker
        
        # Import images to Docker
        import_docker_images
        
        # Update kubelet configuration
        update_kubelet_config
        
        # Restart kubelet
        restart_kubelet
        
        # Optionally stop containerd
        read -p "Do you want to stop and disable containerd? (y/n): " -n 1 -r
        echo
        if [[ $REPLY =~ ^[Yy]$ ]]; then
            stop_containerd
        fi
        
        # Uncordon the node
        uncordon_node
        
        # Verify migration
        verify_migration
        
        # Create offline package for air-gapped systems
        create_offline_package
        
    else
        # Offline mode - use pre-downloaded packages
        print_message "Installing from offline packages..." "$YELLOW"
        
        # Check if offline packages exist
        if [ ! -d "${OFFLINE_PACKAGES_DIR}" ]; then
            print_message "Offline packages not found. Run script in online mode first." "$RED"
            exit 1
        fi
        
        drain_node
        install_docker offline
        configure_docker
        import_docker_images
        update_kubelet_config
        restart_kubelet
        
        read -p "Do you want to stop and disable containerd? (y/n): " -n 1 -r
        echo
        if [[ $REPLY =~ ^[Yy]$ ]]; then
            stop_containerd
        fi
        
        uncordon_node
        verify_migration
    fi
    
    print_message "====================================" "$GREEN"
    print_message "Migration completed successfully!" "$GREEN"
    print_message "Backup directory: ${BACKUP_DIR}" "$GREEN"
    print_message "Log file: ${LOG_FILE}" "$GREEN"
    print_message "====================================" "$GREEN"
    
    # Print next steps
    print_message "\nNext steps:" "$YELLOW"
    print_message "1. Verify all pods are running: kubectl get pods --all-namespaces" "$NC"
    print_message "2. Test creating a new pod with Docker runtime" "$NC"
    print_message "3. If using multiple nodes, repeat this process on each node" "$NC"
    print_message "4. For air-gapped systems, copy ${BACKUP_DIR}/offline-migration-package.tar.gz" "$NC"
}

# Run main function
main "$@"
