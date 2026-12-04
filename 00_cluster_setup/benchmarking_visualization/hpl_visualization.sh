#!/bin/bash
# 10-hpl-benchmark-visualization.sh
# Set up a JupyterLab environment and a notebook that plots the HPL GFLOPs
# recorded by scripts 05, 06 and 08, then launch JupyterLab.
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

VENV_DIR="${VENV_DIR:-$HOME/hplScores}"
RESULTS_DIR="${RESULTS_DIR:-$HOME/hpl/results}"
NOTEBOOK_DIR="${NOTEBOOK_DIR:-$HOME/hpl/notebooks}"
NOTEBOOK_FILE="$NOTEBOOK_DIR/hpl_benchmark.ipynb"
JUPYTER_BIND="${JUPYTER_BIND:-0.0.0.0}"
JUPYTER_PORT="${JUPYTER_PORT:-8889}"

stage "Creating the Python virtual environment" "keeps JupyterLab and plotting deps out of the system Python"
if [[ -f "$VENV_DIR/bin/activate" ]]; then
    info "Virtual environment already exists at $VENV_DIR, reusing it"
else
    run python3 -m venv "$VENV_DIR"
fi
set +u
# shellcheck disable=SC1091
source "$VENV_DIR/bin/activate"
set -u

stage "Installing JupyterLab and plotting packages" "jupyterlab, ipywidgets, plotly, jupyter-dash"
run pip install --upgrade jupyterlab ipywidgets plotly jupyter-dash

stage "Generating the benchmark notebook" "re-scans $RESULTS_DIR every time the plot cell runs, so reruns of 05/06/08 show up without editing anything"
run mkdir -p "$NOTEBOOK_DIR"
if [[ -f "$NOTEBOOK_FILE" ]]; then
    info "$NOTEBOOK_FILE already exists, leaving your copy in place"
else
    info "Writing $NOTEBOOK_FILE"
    cat > "$NOTEBOOK_FILE" <<'EOF'
{
 "cells": [
  {
   "cell_type": "markdown",
   "metadata": {},
   "source": [
    "# HPL Benchmark Results\n",
    "\n",
    "Scans `~/hpl/results` for HPL output logs (written by scripts `05`, `06` and `08`) and plots the achieved GFLOPs per configuration.\n",
    "\n",
    "Re-run the cell below any time after a new benchmark finishes - no need to copy numbers in by hand."
   ]
  },
  {
   "cell_type": "code",
   "execution_count": null,
   "metadata": {},
   "outputs": [],
   "source": [
    "import re\n",
    "from pathlib import Path\n",
    "import plotly.express as px\n",
    "\n",
    "RESULTS_DIR = Path.home() / 'hpl' / 'results'\n",
    "\n",
    "LABELS = {\n",
    "    'hpl-source-build-': 'Compute: compiled OpenMPI + OpenBLAS',\n",
    "    'hpl-intel-mkl-': 'Compute: Intel oneAPI toolkits',\n",
    "    'hpl-': 'Head: repo OpenMPI + OpenBLAS',\n",
    "}\n",
    "\n",
    "def label_for(path):\n",
    "    name = path.name\n",
    "    for prefix in ('hpl-source-build-', 'hpl-intel-mkl-', 'hpl-'):\n",
    "        if name.startswith(prefix):\n",
    "            return LABELS[prefix]\n",
    "    return name\n",
    "\n",
    "# Matches an HPL result line, e.g.:\n",
    "# WR11C2R4       21976   164     1     1              12.34              3.9876e+01\n",
    "pattern = re.compile(r'^WR\\S+\\s+(\\d+)\\s+(\\d+)\\s+(\\d+)\\s+(\\d+)\\s+([\\d.]+)\\s+([\\d.eE+-]+)\\s*$', re.MULTILINE)\n",
    "\n",
    "rows = []\n",
    "for log_file in sorted(RESULTS_DIR.glob('hpl-*.log')):\n",
    "    text = log_file.read_text(errors='ignore')\n",
    "    matches = pattern.findall(text)\n",
    "    if not matches:\n",
    "        continue\n",
    "    n, nb, p, q, t, gflops = matches[-1]\n",
    "    rows.append({\n",
    "        'file': log_file.name,\n",
    "        'label': f'{label_for(log_file)} (P={p}, Q={q})',\n",
    "        'gflops': float(gflops),\n",
    "    })\n",
    "\n",
    "if not rows:\n",
    "    print(f'No HPL result logs with a parseable Gflops line found under {RESULTS_DIR}')\n",
    "else:\n",
    "    x = [r['label'] for r in rows]\n",
    "    y = [r['gflops'] for r in rows]\n",
    "    fig = px.bar(x=x, y=y, labels={'x': 'Configuration', 'y': 'GFLOPs'}, title='HPL benchmark results')\n",
    "    fig.show()"
   ]
  }
 ],
 "metadata": {
  "kernelspec": {
   "display_name": "Python 3 (hplScores)",
   "language": "python",
   "name": "python3"
  },
  "language_info": {
   "name": "python",
   "version": "3"
  }
 },
 "nbformat": 4,
 "nbformat_minor": 5
}
EOF
fi

stage "Launching JupyterLab" "copy the token from the URL printed below, then open http://<headnode_public_ip>:${JUPYTER_PORT}"
info "Binding to ${JUPYTER_BIND}:${JUPYTER_PORT} - open hpl_benchmark.ipynb from $NOTEBOOK_DIR once connected"
run jupyter lab --ip "$JUPYTER_BIND" --port "$JUPYTER_PORT" --no-browser --notebook-dir "$NOTEBOOK_DIR"