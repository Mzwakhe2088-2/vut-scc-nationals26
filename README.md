# vut-scc-nationals26
CHPC 2026 National Student Cluster Competition — Cluster setup, Apptainer recipes, and benchmark run/tuning scripts

# CHPC 2026 National Student Cluster Competition (`chpc-scc-2026`)

Cluster bootstrap, Apptainer recipes, and benchmark run/tuning scripts for the **2026 CHPC National Student Cluster Competition** (Stellenbosch University, Dec 6–11, 2026).

---

## 1. Repository Structure

```text
chpc-scc-2026/
├── 00_cluster_setup/          # Run Sunday night after hardware pickup
│   ├── 01_network_bridge.sh   # Layer 2 br0 + NAT gateway setup
│   ├── 02_storage_nfs.sh      # Shared /home + IO500 persistent mount
│   ├── 03_slurm_munge.sh      # Sync UIDs/GIDs, munge key, slurm.conf
│   └── 04_health_check.sh     # Verifies ping, iperf3, NFS, Slurm, and MPI
├── day1_mon/                  # Due Monday 17:50 (20% total weight)
│   ├── hpl/                   # High-Performance Linpack (7%)
│   ├── hpcg/                  # High-Performance Conjugate Gradients (7%)
│   └── io500/                 # IO500 isc26_v2 across >=2 nodes (6%)
├── day2_tue/                  # Due Tuesday 17:50
│   ├── specfem3d/             # SPECFEM3D v4.1.1 (MPI-enabled HDF5)
│   └── ecsim/                 # OPEM v1.4 PEM fuel-cell simulation
├── day3_wed/                  # Due Wednesday 17:50
│   ├── wrf/                   # Weather Research & Forecasting
│   ├── llamacpp/              # llama.cpp v0.6.0 (bench, batched, perplexity)
│   └── matlab/                # MATLAB challenge workload
├── day4_thu/                  # Due Thursday 12:00 (Final)
│   └── exahype2/              # ExaHyPE 2 / Peano 4 (CPU-only challenge)
└── common/                    # Shared logging & hardware auto-detect helpers
