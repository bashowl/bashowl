# What Debian asks of a new package

Checked on 1 January 2027 against Debian's own pages, Policy 4.7.4 and the Developer's Reference 14.18. Debian changes its rules, so look
again before the upload. "Package" below means the work on the source package in `debian/`, and "you" the person who owns the project.

## The dates

The [release team](https://release.debian.org/testing/freeze_policy.html) has set these for Debian 14 ("forky"):

| Date | What happens |
|---|---|
| 15 March 2027 | No large or disruptive changes any more |
| **15 April 2027** | **A package that isn't in testing by now will not be in Debian 14** |
| 15 May 2027 | Without tests of its own, a package changes only after a manual review. With them, 20 days after the upload |
| Not set yet | Every change needs a manual review |

The way to testing, counted back from 15 April. The times are what the queues showed on 1 January, not promises:

| Step | How long | At the latest |
|---|---|---|
| Send the intent to package | minutes | now |
| Find a sponsor | 77 [such requests](https://bugs.debian.org/sponsorship-requests) for new packages are open, half of them for six weeks or longer. For 51 others, the page lists the request as done | ask on 1 February, as PLAN.md says |
| Review by the [team for new packages](https://wiki.debian.org/Teams/DFSG) | of the 64 packages [waiting](https://ftp-master.debian.org/new.html), the oldest has waited a month, most less than three weeks | upload by early March |
| A second upload, source only, because testing takes only what Debian's machines built | a day or two | end of March |
| From unstable to testing | 5 days at medium urgency, 10 at low | 5 April, to have some room |

The request to a sponsor needs a finished package. The intent doesn't: the
[Developer's Reference](https://www.debian.org/doc/manuals/developers-reference/pkgs.html#new-packages) asks for it as a plan, before the work.

The decision whether this is good enough for Debian 14 comes by 1 March, which leaves little room. So the first upload can go to Debian's
"experimental". The review of a new package happens there too, and nothing moves from there to testing by itself. After a yes, a normal
upload to unstable follows. After a no, the package stays where only people who ask for it get it.

## Met

| What Debian asks | How we know |
|---|---|
| A free licence | GPL-3.0-or-later in [LICENSE](../../LICENSE), and bash has the same |
| Needs only what is in Debian | bash and the C library; `procps` and `git` are optional |
| A source package that builds without network, and tests of its own | `debian/`, and `make check-package` builds it in a clean Debian testing, checks it with lintian and runs the tests |
| The licence and source of every file | `debian/copyright`. The source package leaves out `docs/`, which has a compiled plugin and a built font without its source |
| A manual page for every command | `man bashowl` |
| A name nobody else uses | no package and no file `bashowl` in Debian unstable, and none among the packages [being worked on](https://www.debian.org/devel/wnpp/being_packaged) or [requested](https://www.debian.org/devel/wnpp/requested) |
| No network during the build or in use | the C source and the scripts in `src/` open no connection |
| Changes nothing of the user's by itself | each person adds one line to `~/.bashrc` |
| AI tools are allowed | Debian [voted in August 2026](https://www.debian.org/vote/2026/vote_002): whoever sends the work must understand, review and test it, and answers for it. Saying that AI helped is encouraged, not required |

## Missing

| What Debian asks | What is missing | Who |
|---|---|---|
| It works on every kind of computer Debian has | `make check-package` builds and tests it on amd64 and i386. Nobody has tried it on arm64 or a big-endian system yet | package |
| A maintainer with a working address | the address in our commits is GitHub's "noreply", which takes no mail. Debian sends bug reports there, and shows it to everyone | you |
| The changelog closes the intent to package | that needs its bug number | you send it, then package |
| An account on [mentors.debian.net](https://mentors.debian.net/intro-maintainers/) and a GnuPG key to sign the upload | both | you |
| Good enough to support for years | 0.0 calls itself a prototype, and shows nothing for commands it doesn't know | the versions in PLAN.md, and you decide by 1 March |

Debian doesn't ask for a review by someone outside. That is our own condition for a release before 1.0, and nobody has done one yet.

Worth doing, though Debian doesn't insist: name a person in `debian/copyright` instead of "The bashowl authors", and put a line with
copyright and licence at the top of each source file.

## Sending the two messages

They follow the templates of Debian's tool `reportbug` 13.6.0 and of [mentors.debian.net](https://mentors.debian.net/sponsors/rfs-howto/).

1. Replace everything in `[SQUARE BRACKETS]`, except `[ITP]` in a subject. Read each sentence that says "I", and change what isn't true for you.
2. Send [intent-to-package.txt](intent-to-package.txt) as plain text, from the address in it. The lines from "Package:" on belong in the
   message itself. Debian answers with a bug number, which goes into `debian/changelog`.
3. When the package is finished and on mentors.debian.net, send [request-for-sponsor.txt](request-for-sponsor.txt) the same way. Its two links to
   mentors.debian.net open only from then on.
4. Everything sent is public for good, the address too.
