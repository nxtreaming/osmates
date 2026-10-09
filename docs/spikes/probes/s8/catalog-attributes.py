import re
import sys

# Long UTF-16 runs in a catalog are its submission ID and OS list.
for path in sys.argv[1:]:
    data = open(path, "rb").read()
    runs = {m.decode("utf-16-le") for m in re.findall(rb"(?:[0-9A-Za-z_,]\x00){20,}", data)}
    print(path, sorted(runs))
