"""Add fixed progress markers to the pinned iOS binding, without logging any application data."""
from pathlib import Path

def before(name, call, label):
    path = Path("internal/bootstrap") / name
    text = path.read_text()
    line = "\n\t" + call + "\n"
    if text.count(line) != 1:
        raise RuntimeError("Update bootstrap marker for " + call)
    path.write_text(text.replace(line, '\n\tlog.Info("drive:' + label + '")' + line))

before("run.go", "InitDB()", "sqlite-open")
before("db.go", "db.Init(dB)", "sqlite-migrate")
before("run.go", "data.InitData()", "users")
before("run.go", "InitStreamLimit()", "online")
path = Path("openlistlib/server.go")
source = path.read_text()
line = "\n\tbootstrap.Init()\n"
if source.count(line) != 1:
    raise RuntimeError("Update binding bootstrap marker")
path.write_text(source.replace(line, line + '\tlog.Info("drive:admin")\n'))
