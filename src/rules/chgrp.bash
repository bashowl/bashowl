# chgrp: gives files another group
# kind: 1
# options: -R, -c, -v, -f, -h, -H, -L, -P, --recursive, --changes, --verbose, --silent, --quiet, --dereference, --no-dereference,
#     --preserve-root, --no-preserve-root, --reference=b.log
# declined: -R -L -h
# folder: echo 'GET / 200' > a.log; echo 'GET /x 404' > b.log; mkdir old closed; echo 1 > old/c.log; ln -s ../b.log old/link.log; ln -s a.log link; ln -s nowhere lost; echo x > 'my file'; chmod 0 closed
# examples:
#   $ chgrp 1 link
#   you are not in that group, so chgrp will refuse
#   $ sudo chgrp 1 a.log
#   changes the group of 1 file (10 B): a.log
#   $ sudo chgrp 1 a.log b.log ./a.log
#   changes the group of 2 files (21 B): a.log  b.log
#   $ sudo chgrp 1 link
#   changes the group of 1 file (10 B): a.log
#   $ sudo chgrp -h 1 link
#   changes the group of 1 file (5 B): link
#   $ sudo chgrp -R 1 old
#   changes the group of 2 files and 1 folder (10 B): old  old/link.log  old/c.log
#   $ sudo chgrp -R -H 1 old
#   no preview: old/link.log is a link, and -H changes the file behind it
#   $ chgrp "" a.log
#   $ chgrp 1x a.log
#   there is no group 1x
#   $ chgrp --reference=b.log a.log
#   $ chgrp 1 nofile
#   nofile does not exist
#   $ chgrp 1 *.txt
#   nothing matches *.txt
#   $ chgrp 1 lost
#   lost is a broken link, so chgrp cannot change it
#   $ sudo chgrp 1 "my file"
#   changes the group of 1 file (2 B): my file
#   $ chgrp 1 closed/x
#   no preview: you may not look inside closed
#   $ chgrp 1 /etc/passwd
#   /etc/passwd belongs to someone else, so chgrp will refuse it

_owl_chgrp() { _owl_load chown && { local group=1; _owl_change_owner "$@"; }; }
