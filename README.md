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
```

---

## 2. Cluster Topology (3-Node Switchless Architecture)

Because our staging cluster operates without a physical network switch, **Compute Node 1** (4 NICs) acts as both a **Layer 2 Linux Network Bridge (`br0`)** and the **NAT Internet Gateway** on subnet `10.100.50.0/24`:

| Node | Hostname | Cluster Interface | IPv4 Address | Role |
| :--- | :--- | :--- | :--- | :--- |
| **Head Node** (1 NIC) | `headnode` | `<IF_LAN>` | `10.100.50.10/24` | Slurm controller (`slurmctld`), NFS server, login/build node |
| **Compute Node 1** (4 NICs) | `compute01` | `br0` (`<IF_TO_HEAD>` + `<IF_TO_COMP2>`) | `10.100.50.20/24` | Compute node (`slurmd`), Layer 2 bridge, NAT gateway (`<IF_WAN>`) |
| **Compute Node 2** (2 NICs) | `compute02` | `<IF_LAN>` | `10.100.50.30/24` | Compute node (`slurmd`) |

---

## 3. Standard 3-Script Benchmark Pattern

Every benchmark directory follows the exact same three-stage execution workflow:

1. **`01_build.sh`** — Loads required modules (`Lmod`), checks out the exact pinned release tag (zero source edits where prohibited), compiles with native CPU flags, and verifies the output binary.
2. **`02_verify_baseline.sh`** — Runs a small official test case across nodes via `srun`/`mpirun` to validate MPI communication, storage writes, and a known-good baseline score.
3. **`03_tune_sweep.sh`** — Sweeps ranks, threads, NUMA pinning, block/tile sizes, and batch parameters while logging each run into an isolated `results/YYYYMMDD_HHMMSS/` directory.

---

## 4. Competition Schedule & Gating Rules

* **Sequential Unlocking:** Next-day benchmark inputs are only released after the current day's deliverables are validly submitted and approved. Early submissions unlock the next day's workload early.
* **Strict Version & Source Rules:**
  * **IO500 (`isc26_v2`):** Must use persistent physical storage across >= 2 nodes via a POSIX filesystem (no ramdisks/`tmpfs`).
  * **SPECFEM3D (`v4.1.1`) & `llama.cpp` (`v0.6.0`):** Source code modifications are prohibited; optimize via build flags and runtime tuning only.
  * **ExaHyPE 2 (`Peano 4`):** CPU-only execution; document all compiler flags, MPI ranks, and thread affinity settings.

---

## 5. Git Collaboration Workflow

* `main` is branch-protected. Never push directly to `main`.
* Create a branch for each task:
  ```bash
  git checkout -b feat/<benchmark-or-task>
  ```
* Verify that `build/`, `results/`, `venv/`, `*.sif`, and `*.gguf` are ignored before committing.
* Open a Pull Request and request **1 teammate review** before merging into `main`.
