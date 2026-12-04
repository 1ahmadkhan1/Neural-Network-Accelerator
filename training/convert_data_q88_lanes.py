"""
Lane-packed weight MIFs for the concurrent accelerator (System_Accelerated_Concurrent).

The concurrent accelerator reads one LANES*16-bit word per input index j and
gets the Q8.8 weights of LANES output neurons at once:

    word k = g * n_in + j                 g = neuron group (n // LANES), j = input
    bits [16*l +: 16] = w[g*LANES + l][j] l = lane (n % LANES)

so this script writes W transposed and packed, 16 neurons per 256-bit word.
Lanes past the last real neuron (W3 has 10 of 16) are zero. Quantization is
identical to convert_data_q88.py (round half away from zero, saturate), and
the biases are unchanged, so the original b1/b2/b3.mif files are reused.

Output (WIDTH=256):
    weights_biases/lanes/w1.mif   DEPTH=784   (16 neurons x 784 inputs)
    weights_biases/lanes/w2.mif   DEPTH=16    (16 x 16)
    weights_biases/lanes/w3.mif   DEPTH=16    (10 x 16, 6 padding lanes)

Run from the repository root:
    python training/convert_data_q88_lanes.py
"""
import math
from pathlib import Path

import numpy as np

LANES = 16
Q_FRAC = 8
SCALE = 2 ** Q_FRAC
Q_MIN = -32768
Q_MAX = 32767


def float_to_q8_8(value: float) -> int:
    scaled = value * SCALE
    q = int(math.copysign(math.floor(abs(scaled) + 0.5), scaled))
    return max(Q_MIN, min(Q_MAX, q))


def pack_lanes(w: np.ndarray) -> list:
    """Return the list of 256-bit words (as Python ints), one per (group, input)."""
    n_out, n_in = w.shape
    num_groups = (n_out + LANES - 1) // LANES
    words = []
    for group in range(num_groups):
        for j in range(n_in):
            word = 0
            for lane in range(LANES):
                neuron = group * LANES + lane
                q = float_to_q8_8(float(w[neuron, j])) if neuron < n_out else 0
                word |= (q & 0xFFFF) << (16 * lane)
            words.append(word)
    return words


def save_lane_mif(w: np.ndarray, filename: Path) -> None:
    words = pack_lanes(w)
    filename.parent.mkdir(parents=True, exist_ok=True)
    with open(filename, "w") as f:
        f.write(f"WIDTH={LANES * 16};\n")
        f.write(f"DEPTH={len(words)};\n\n")
        f.write("ADDRESS_RADIX=HEX;\n")
        f.write("DATA_RADIX=HEX;\n\n")
        f.write("CONTENT BEGIN\n")
        for addr, word in enumerate(words):
            f.write(f"    {addr:X} : {word:0{LANES * 4}X};\n")
        f.write("END;\n")


def read_mif_values(filename: Path) -> dict:
    """Parse a MIF's CONTENT section into {address: value}."""
    values = {}
    in_content = False
    for line in open(filename):
        line = line.strip()
        if line.startswith("CONTENT BEGIN"):
            in_content = True
            continue
        if line.startswith("END"):
            break
        if in_content and ":" in line:
            addr, val = line.rstrip(";").split(":")
            values[int(addr, 16)] = int(val, 16)
    return values


def cross_check(w: np.ndarray, lane_mif: Path, rowmajor_mif: Path) -> None:
    """Every weight in the lane-packed MIF must equal the same weight in the
    original row-major MIF (address n * n_in + j). Proves the layout transform."""
    n_out, n_in = w.shape
    lanes = read_mif_values(lane_mif)
    rows = read_mif_values(rowmajor_mif)
    checked = 0
    for neuron in range(n_out):
        for j in range(n_in):
            group, lane = divmod(neuron, LANES)
            from_lanes = (lanes[group * n_in + j] >> (16 * lane)) & 0xFFFF
            from_rows = rows[neuron * n_in + j]
            if from_lanes != from_rows:
                raise SystemExit(f"{lane_mif}: w[{neuron}][{j}] = {from_lanes:04X} but {rowmajor_mif} has {from_rows:04X}")
            checked += 1

    # Padding lanes are never written out by the RTL, so a packing bug that
    # spills into them would not show up in any output; only this catches it
    for address, word in lanes.items():
        group = address // n_in
        real_lanes = min(n_out - group * LANES, LANES)
        for lane in range(real_lanes, LANES):
            if (word >> (16 * lane)) & 0xFFFF:
                raise SystemExit(f"{lane_mif}: word {address:X} lane {lane} is padding but not zero")
    print(f"  {lane_mif}: {len(lanes)} words, {checked} weights cross-checked against {rowmajor_mif.name}")


if __name__ == "__main__":
    root = Path(__file__).resolve().parent.parent
    data = np.load(root / "training" / "trained_dnn.npz")
    out = root / "weights_biases" / "lanes"
    orig = root / "weights_biases"

    for layer, key in (("w1", "predictor/l1/W"), ("w2", "predictor/l2/W"), ("w3", "predictor/l3/W")):
        w = data[key]
        save_lane_mif(w, out / f"{layer}.mif")
        cross_check(w, out / f"{layer}.mif", orig / f"{layer}.mif")

    print("Done: generated lane-packed 256-bit MIF files in", out)
