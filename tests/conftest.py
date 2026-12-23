import sys
from pathlib import Path

# The notebook template is plain Python so its CDC logic can be tested without Spark or Fabric.
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "notebooks"))
