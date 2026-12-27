"""Prepare the fixed B025 network for native offline research. No weights go in the app."""

from pathlib import Path
import sys

import numpy as np
import coremltools as ct
import torch

from bayer_bench import load


def convert(root, output):
    model = load("pmrid", root.resolve(), "cpu").net
    # 64 reflected sensor pixels on all sides, then four packed Bayer phases.
    shape = (1, 4, 576, 832)
    with torch.no_grad():
        traced = torch.export.export(model, (torch.zeros(shape),)).run_decompositions({})
    program = ct.convert(
        traced,
        inputs=[ct.TensorType(name="sensor", shape=shape, dtype=np.float32)],
        outputs=[ct.TensorType(name="estimate", dtype=np.float32)],
        convert_to="mlprogram",
        minimum_deployment_target=ct.target.macOS15,
        compute_precision=ct.precision.FLOAT16,
        skip_model_load=True,
    )
    program.save(str(output))


if __name__ == "__main__":
    convert(Path(sys.argv[1]), Path(sys.argv[2]))
