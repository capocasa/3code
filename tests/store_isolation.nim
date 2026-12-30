## Isolation for in-process tests that exercise `:provider` / `:model`.
##
## A switch writes the per-directory sticky current into the working
## directory's own `.3code` store (`[settings] dirconfig = "project"` is
## the default). A test process runs with the checkout as its cwd, so an
## unisolated suite pins the developer's repository to whatever provider
## the test happened to pick — the reported "provider and model switched
## to nvidia/laguna-xs-2.1 by itself" bug, which then overrides every
## parent directory's pick on the next real session.
##
## `isolateDirStore` sends the store to the user config root instead,
## which those suites already point at a temp directory through
## XDG_CONFIG_HOME.
import threecode/dirsettings

proc isolateDirStore*(): string =
  ## Switch the directory store to the user config root and return the
  ## previous location for `restoreDirStore`.
  result = dirConfigLocation
  dirConfigLocation = "user"

proc restoreDirStore*(saved: string) =
  dirConfigLocation = saved
