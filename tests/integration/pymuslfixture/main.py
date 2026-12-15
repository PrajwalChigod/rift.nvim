def greet(name: str) -> str:
    return f"hello {name.upper()}"


# Planted on purpose: the suite asserts ty reports it.
wrong: int = greet("rift")
