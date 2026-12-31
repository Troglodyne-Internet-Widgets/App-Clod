perlbrew has a perl of the floor of this distribution, {{perl}}, and the
modules that it needs.  Before you say that a change works, run the tests with
it, and with the perl on the `PATH`:

```
{{root}}/perls/{{perl}}/bin/perl {{root}}/perls/{{perl}}/bin/prove -lr t
```

After you commit, the bot runs this command too.  If a test fails, the bot
gives you one more run to fix it.  If the test still fails after that, the
pull request becomes a draft, and it names the tests that fail.

`perlbrew list` names the perls of perlbrew.  You cannot install a perl, nor
a module into one of them.  If a test fails with that perl because a module
is missing, say so in your report.
