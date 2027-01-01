# cp: copies files and folders
# kind: 1
# options: -f, -i, -r, -R, -a, -p, -v, -n, -d, --force, --interactive, --recursive, --archive, --verbose, --no-clobber, --preserve,
#     --preserve=mode
# declined: -b, -H, -l, -L, -P, -s, -S .bak, -t old, -T, -u, -x, -Z, --backup, --parents, --link, --symbolic-link, --update,
#     --no-preserve=mode, --remove-destination, --attributes-only, --reflink, --sparse=never, --no-dereference, --dereference,
#     --one-file-system, --strip-trailing-slashes, --suffix=.bak, --target-directory=old, --no-target-directory, --context
# folder: echo 'GET / 200' > a.log; echo 'GET /x 404' > b.log; mkdir old; echo x > old/a.log
# examples:
#   $ cp a.log c.log
#   creates 1 file: c.log
#   $ cp a.log b.log
#   overwrites 1 file (11 B): b.log
#   $ cp a.log b.log old
#   overwrites 1 file (2 B): old/a.log
#   creates 1 file: old/b.log
#   $ cp -n a.log b.log
#   b.log exists, so -n leaves it alone
#   $ cp old new
#   old is a folder, so cp skips it without -r
#   $ cp -r old new
#   creates 1 file and 1 folder: new  new/a.log
#   $ cp -r old old/sub
#   no preview: this copies a folder into itself
#   $ cp a.log a.log
#   a.log and a.log are the same file
#   $ cp nofile old
#   nofile does not exist
#   $ cp a.log nofolder/
#   nofolder/ is not a folder, so cp will refuse
#   $ cp -u a.log b.log
#   no preview: -u is not covered yet

_owl_cp() {
  _owl_load mv && _owl_words "$@" && _owl_only firRapvnd '--force|--interactive|--recursive|--archive|--verbose|--no-clobber|--preserve' 'bHlLPstTuSxZ' || return
  _owl_has f force && needs=either; _owl_place cp
}
