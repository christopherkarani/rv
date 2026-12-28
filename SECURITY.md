# Security

A harmful command that rv lets an agent run, a real key that reaches an agent, a
log or a wrong service, and a way out of a box are security bugs. Please report
them privately.

## Reporting one

Open the [Security tab](https://github.com/christopherkarani/rv/security) and
choose **Report a vulnerability**. Please do not open a public issue for it.

It helps to have:

- the version (`rv --version`) and your system
- the agent, and whether it ran in a box
- the smallest command, file or setting that shows it
- what rv did, and what it should have done

## What counts

- a harmful command or a read of a key file that rv stops in one spelling and
  lets run in another
- an error, a timeout or a damaged file that makes rv let something run that it
  would have stopped
- a real key where only its stand-in should be
- a box that reaches your computer, your network or files outside its project
- a file from a box that runs here without your yes
- a download that rv installs although its release key did not sign it

[Section 12 of ARCHITECTURE.md](ARCHITECTURE.md#12-what-it-protects-against-honestly)
says what rv does not protect against. What stands there is known, but a better
idea for it is welcome as an issue.

## Which versions

Only the newest release gets fixes. The rv that was written in Swift ended with
0.3.3.

## Checking a release by hand

`SHA256SUMS` names every file of a release, and rv's release key signs it. The
installer and `rv upgrade` check both by themselves. By hand, with the line
`release_ssh_allowed_signers` from `install.sh`:

```sh
echo 'rv-release ssh-ed25519 ...' > signers
ssh-keygen -Y verify -f signers -I rv-release -n rv-release \
  -s SHA256SUMS.sig < SHA256SUMS
sha256sum -c --ignore-missing SHA256SUMS
```
