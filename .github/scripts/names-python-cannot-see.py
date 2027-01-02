"""Print a vulture whitelist of names that are used in ways vulture cannot follow.

- A name spelled in a string: the pod scripts load each other with runpy and call
  ``rules["read_initialization"]``. Once the last string goes, the function is reported.
- A field of a pydantic model: it is part of a request or an answer that the app reads.
- An attribute set on someone else's object, such as ``stream.pix_fmt``: its library reads it.

Usage: names-python-cannot-see.py FILE...
"""

import ast
import keyword
import sys
from pathlib import Path

trees = [ast.parse(Path(name).read_text()) for name in sys.argv[1:]]
nodes = [node for tree in trees for node in ast.walk(tree)]
classes = [node for node in nodes if isinstance(node, ast.ClassDef)]

models = {"BaseModel"}
while new := {c.name for c in classes if models & {ast.unparse(base) for base in c.bases}} - models:
    models |= new

names = {n.value for n in nodes if isinstance(n, ast.Constant) and isinstance(n.value, str)}
names |= {
    field.target.id
    for c in classes
    if c.name in models
    for field in c.body
    if isinstance(field, ast.AnnAssign) and isinstance(field.target, ast.Name)
}
names |= {
    n.attr
    for n in nodes
    if isinstance(n, ast.Attribute)
    and isinstance(n.ctx, ast.Store)
    and ast.unparse(n.value) != "self"
}
names = {name for name in names if name.isidentifier() and not keyword.iskeyword(name)}
# vulture reads this as code: a line with a bare name is a use of it.
print("\n".join(sorted(names)))
