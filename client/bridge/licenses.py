"""Collect Python and wheel notices next to the frozen peer."""
import importlib.metadata
import shutil
import sys
import sysconfig
from pathlib import Path


def collect(destination):
    destination.mkdir()
    shutil.copyfile(Path(sysconfig.get_path("stdlib")) / "LICENSE.txt", destination / "Python.txt")
    for dist in importlib.metadata.distributions():
        for file in dist.files or ():
            if file.name.lower().startswith(("license", "copying", "notice", "authors")):
                path = destination / dist.name / file.name
                path.parent.mkdir(exist_ok=True)
                shutil.copyfile(dist.locate_file(file), path)


if __name__ == "__main__":
    collect(Path(sys.argv[1]) / "Notices")
