# LLAMA.CPP Benchmark setup and guide

start running these commands from ```/shared```
## building the llama.cpp program from source (with gpu features enabled)

sudo dnf install git gcc gcc-c++ make cmake

```
git clone https://github.com/ggml-org/llama.cpp.git
cd llama.cpp

# AMD
# cmake -B build -DGGML_HIP=ON -DGGML_RPC=ON -DAMDGPU_TARGETS=gfx1100   # set your GPU's gfx target

# Anything with Vulkan support (NVIDIA, AMD, Intel)
# cmake -B build -DGGML_VULKAN=ON -DGGML_RPC=ON

## NVIDIA
cmake -B build -DGGML_CUDA=ON -DGGML_RPC=ON
cmake --build build --config Release -j
```

please note that : After building binaries will be available in: ```./build/bin/```  and verify that the llama cli tool is working by entering ```./build/bin/llama-cli --help```

## How to use the setup scripts
first installs the packages on the headnode then passes on the execution to the computenode
```
# GPU cluster
bash headnode_install.sh --mode gpu --nodes "compute01 compute02"

# CPU-only cluster
bash headnode_install.sh --mode cpu --nodes "compute01 compute02"

# GPU build, but let nodes without a GPU run on CPU
bash headnode_install.sh --mode gpu --allow-cpu-fallback --nodes "compute01 compute02"
```

## how to start running the benchmarks

### Single Node Benchmarks, just as a sanity check
```/shared/llama-cpp/scripts/single_node_bench.sh```

### Multinode Benchmarks, with GPU/CPU usage
```/shared/llama-cpp/scripts/multinode_bench.sh```

## Notes

- decided to use rpc server for the distribution of the workload