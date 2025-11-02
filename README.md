# Kubernetes Runtime Migration: containerd to Docker

## Overview

This collection of scripts provides a comprehensive solution for migrating a Kubernetes cluster from containerd to Docker as the container runtime, while preserving all existing container images.

## Scripts Included

1. **migrate-containerd-to-docker.sh** - Main migration script for individual nodes
2. **cluster-migration-orchestrator.sh** - Orchestrates migration across entire cluster
3. **verify-and-rollback.sh** - Verification and rollback capabilities

## Features

- ✅ Preserves all existing container images during migration
- ✅ Supports both online and air-gapped environments
- ✅ Creates comprehensive backups before migration
- ✅ Automated verification of migration success
- ✅ Rollback capability if issues occur
- ✅ Cluster-wide orchestration for multi-node environments
- ✅ Detailed logging and reporting

## Prerequisites

- Root access on all nodes
- Kubernetes cluster with containerd runtime
- kubectl configured with cluster admin access
- Sufficient disk space for image exports (2x current image storage)
- For online mode: Internet connectivity for Docker installation
- For offline mode: Pre-downloaded packages from online run

## Migration Process

### Single Node Migration

For migrating a single node (or testing on one node first):

```bash
# Make script executable
chmod +x migrate-containerd-to-docker.sh

# Run migration (online mode - with internet)
sudo ./migrate-containerd-to-docker.sh

# For offline/air-gapped systems (after running online mode once)
sudo ./migrate-containerd-to-docker.sh --offline
```

### Cluster-Wide Migration

For migrating an entire cluster:

```bash
# Make scripts executable
chmod +x cluster-migration-orchestrator.sh
chmod +x migrate-containerd-to-docker.sh

# Run cluster-wide migration
sudo ./cluster-migration-orchestrator.sh
```

### Verification

After migration, verify the success:

```bash
# Make script executable
chmod +x verify-and-rollback.sh

# Run verification
sudo ./verify-and-rollback.sh verify
```

### Rollback (if needed)

If issues occur and you need to rollback:

```bash
# Rollback to containerd
sudo ./verify-and-rollback.sh rollback
```

## Migration Workflow

### Phase 1: Preparation
1. Check current runtime (containerd)
2. Create backup directories
3. Export all containerd images
4. Download Docker packages (for offline use)

### Phase 2: Node Migration
1. Drain the node (move workloads)
2. Install Docker
3. Configure Docker daemon
4. Import images to Docker
5. Update kubelet configuration
6. Restart kubelet with Docker runtime

### Phase 3: Verification
1. Verify Docker runtime is active
2. Check all images are available
3. Test pod creation with Docker
4. Verify node status in cluster

### Phase 4: Cleanup (Optional)
1. Stop and disable containerd
2. Clean up temporary files

## Air-Gapped Environment Support

### Preparation (On Internet-Connected System)

1. Run the migration script in online mode first:
```bash
sudo ./migrate-containerd-to-docker.sh
```

2. This creates an offline package at:
```
/var/backups/k8s-migration-*/offline-migration-package.tar.gz
```

3. Copy this package to your air-gapped environment

### Migration (On Air-Gapped System)

1. Extract the offline package:
```bash
tar -xzf offline-migration-package.tar.gz
```

2. Run migration in offline mode:
```bash
sudo ./migrate-script.sh --offline
```

## Important Directories

- **Backup Directory**: `/var/backups/k8s-migration-[timestamp]/`
  - Contains all backups, exported images, and logs
  
- **Exported Images**: `/var/backups/k8s-migration-[timestamp]/exported-images/`
  - All containerd images exported as tar files
  
- **Offline Packages**: `/var/backups/k8s-migration-[timestamp]/offline-packages/`
  - Docker installation packages for offline use

## Configuration Files Modified

The migration script modifies the following files:

1. `/etc/docker/daemon.json` - Docker daemon configuration
2. `/var/lib/kubelet/config.yaml` - Kubelet configuration
3. `/etc/systemd/system/kubelet.service.d/10-kubeadm.conf` - Kubelet service configuration
4. `/var/lib/kubelet/kubeadm-flags.env` - Kubelet flags

All original files are backed up before modification.

## Troubleshooting

### Issue: Node not ready after migration

Check kubelet logs:
```bash
journalctl -u kubelet -n 100
```

### Issue: Images missing in Docker

Manually import images:
```bash
docker load -i /var/backups/k8s-migration-*/exported-images/[image].tar
```

### Issue: Pods failing to start

Verify Docker daemon configuration:
```bash
docker info
cat /etc/docker/daemon.json
```

### Issue: Cannot connect to Docker daemon

Check Docker service:
```bash
systemctl status docker
systemctl restart docker
```

## Verification Checklist

After migration, ensure:

- [ ] Node shows Docker runtime: `kubectl get nodes -o wide`
- [ ] Docker service is running: `systemctl status docker`
- [ ] All required images present: `docker images`
- [ ] Kubelet is running: `systemctl status kubelet`
- [ ] Node is Ready: `kubectl get nodes`
- [ ] System pods are running: `kubectl get pods -n kube-system`
- [ ] Can create new pods with Docker runtime

## Best Practices

1. **Test First**: Always test on a non-production node first
2. **Backup**: Ensure backups are complete before migration
3. **Maintenance Window**: Schedule migration during maintenance window
4. **Monitor**: Monitor cluster health during and after migration
5. **Document**: Keep migration logs for audit purposes
6. **Gradual Migration**: Migrate nodes gradually, not all at once
7. **Verify Each Node**: Verify each node before proceeding to next

## Recovery from Failed Migration

If a migration fails:

1. Check the migration log:
```bash
cat /var/backups/k8s-migration-*/migration.log
```

2. Attempt rollback:
```bash
sudo ./verify-and-rollback.sh rollback
```

3. If rollback fails, manually restore:
   - Restore kubelet configuration from backups
   - Restart containerd
   - Import images to containerd
   - Restart kubelet

## Security Considerations

- Scripts require root access
- Temporary privileged pods are created for cluster-wide migration
- Ensure scripts are stored securely
- Review Docker daemon configuration for your security requirements
- Consider using private registries for production environments

## Supported Platforms

- Ubuntu 20.04, 22.04
- Debian 10, 11
- RHEL 8, 9
- CentOS 8, 9
- Fedora 35+

## Kubernetes Versions

Tested with:
- Kubernetes 1.24+
- Kubernetes 1.25+
- Kubernetes 1.26+
- Kubernetes 1.27+
- Kubernetes 1.28+

## Known Limitations

1. Some CNI plugins may require reconfiguration
2. Volume plugins may need adjustment for Docker
3. Custom runtime configurations need manual migration
4. Large clusters may take significant time for full migration

## Support and Contribution

For issues or improvements:
1. Check existing troubleshooting steps
2. Review logs in backup directory
3. Verify all prerequisites are met
4. Test in non-production environment first

## License

These scripts are provided as-is for Kubernetes runtime migration purposes.

## Changelog

### Version 1.0
- Initial release with full migration capabilities
- Support for online and offline environments
- Cluster-wide orchestration
- Verification and rollback features
