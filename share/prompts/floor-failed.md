You did this work in an earlier run, and committed it.  After that run, the
bot ran the tests of the commits with {{perl}}, the perl of the floor of
this distribution.  The tests failed:

{{failing}}

The text between the markers below is the end of what the test run printed.

<<<TESTS
{{output}}
TESTS>>>

Find why the tests fail with that perl.  Fix the code or the tests, and
commit the fix on this branch.  After this run, the bot runs the tests with
that perl again.  If they still fail, the pull request becomes a draft, and
it names the tests that fail.

Then answer for all of the work, the earlier run and this one, as the task
above says.
