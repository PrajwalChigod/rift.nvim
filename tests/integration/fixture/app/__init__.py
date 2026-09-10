"""Project-local module, used to prove path parity.

`gd` on `greeting` from main.py must come back as the host path this file
already lives at -- no translation, no mapping table.
"""


def greeting() -> str:
    return "hello from the project"
