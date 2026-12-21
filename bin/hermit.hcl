github-token-auth {
}

sources = ["env:///third_party/hermit", "https://github.com/cashapp/hermit-packages.git", "https://github.com/hacker0x01/hermit-packages.git", "https://github.com/vgijssel/hermit-python-packages.git"]

# uv builds every project venv on its own managed CPython, at the exact version in that
# project's .python-version. Hermit v0.54+ puts a link farm of symlinks ahead of bin/ on
# PATH; a venv based on hermit's python3 records that directory as `home`, and CPython
# 3.12 then cannot find its standard library ("No module named 'encodings'").
env = {
  "UV_PYTHON_PREFERENCE": "only-managed",
}
