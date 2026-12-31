package App::Clod::Config;

# ABSTRACT: The schema of the clod.conf hash, and its validation

use 5.040;
no autovivification;
use warnings FATAL => 'all';
use re '/aasx';
use Clone      ();
use List::Util ();
use Mojo::File ();
use JSON::Validator::Schema::Troglodyne();

use App::Clod::Budget();
use App::Clod::Harness();
use App::Clod::Packages();

my $REPO_RE     = qr{\A [\w.-]+ / [\w.-]+ \z};
my $LOGIN_RE    = qr{\A [\w.-]+ \z};
my $SHA256_RE   = qr{\A [\da-f]{64} \z};
my $HTTP_URL_RE = qr{\A https?://};
my $RUN_AS_RE   = qr{\A [[:lower:]_] [[:lower:]\d_-]* \z};
my $UNIT_RE     = qr{\A [\w@.:-]+ [.]service \z};
my $ABSOLUTE_RE = qr{\A /};
my $REPO        = { type => 'string', pattern => "$REPO_RE" };
my $LOGIN       = { type => 'string', pattern => "$LOGIN_RE" };
my $TEXT        = { type => 'string' };

# The read-only commands, which allowed_tools and read_tools both allow.
our @READ_COMMANDS = map { "Bash($_:*)" } qw{cat head tail wc ls grep cut tr cmp diff stat jq du df};

my sub list_of ( $item, %more )       { return { type => 'array',   items                => $item, default => [], %more } }
my sub section ( $properties, %more ) { return { type => 'object',  additionalProperties => 0, default => {}, properties => $properties, %more } }
my sub seconds ($default)             { return { type => 'integer', minimum              => 1, default => $default } }

our %SCHEMA = (
    type                 => 'object',
    required             => [qw{bot workspace auth}],
    additionalProperties => 0,
    properties           => {
        bot               => $LOGIN,
        workspace         => { type => 'string', minLength => 1 },
        evidence          => { type => 'string', minLength => 1 },
        assets            => { type => 'string', minLength => 1 },
        conformance_cache => { type => 'string', minLength => 1 },
        auth              => section(
            {
                trusted_header  => { type => 'string', minLength => 1 },
                user            => { type => 'string', minLength => 1 },
                password_sha256 => { type => 'string', pattern   => "$SHA256_RE" },
            },
            anyOf => [ { required => ['trusted_header'] }, { required => [qw{user password_sha256}] } ],
        ),
        secrets      => list_of( { type => 'string', minLength => 1 } ),
        github_oauth => {
            type                 => 'object',
            nullable             => 1,
            default              => undef,
            additionalProperties => 0,
            required             => [qw{client_id client_secret}],
            properties           => {
                client_id     => { type => 'string', minLength => 1 },
                client_secret => { type => 'string', minLength => 1 },
            },
        },
        session_max_age  => { type => 'integer', minimum => 60, default => 3600 },
        spokes           => list_of($REPO),
        spoke_orgs       => list_of($LOGIN),
        tool_spokes      => list_of($REPO),
        authorized_users => list_of($LOGIN),
        owners           => list_of($LOGIN),
        minion           => { type => 'string',  nullable => 1, default => undef },
        bot_email        => { type => 'string',  nullable => 1, default => undef },
        github_api       => { type => 'string',  default  => 'https://api.github.com' },
        github_web       => { type => 'string',  default  => 'https://github.com' },
        grafana_url      => { type => 'string',  nullable => 1, default => undef, pattern => "$HTTP_URL_RE" },
        retention_days   => { type => 'integer', minimum  => 1, default => 30 },
        poll_interval    => { type => 'integer', minimum  => 0, default => 60 },
        http_timeout     => seconds(30),
        claude           => section(
            {
                bin           => { type => 'string', default  => 'claude' },
                model         => { type => 'string', nullable => 1, default => undef },
                run_as        => { type => 'string', nullable => 1, default => undef, pattern => "$RUN_AS_RE" },
                timeout       => seconds(3600),
                allowed_tools => list_of( $TEXT, default => [ qw{Read Edit Write Grep Glob Bash(git:*) Bash(prove:*) Bash(perl:*) Bash(dzil:*) Bash(podchecker:*) Bash(perlcritic:*) Bash(perltidy:*) Bash(make:*) Bash(strace:*) Bash(gdb:*) Bash(nytprofhtml:*) Bash(nytprofmerge:*) Bash(clod-cpm:*) Bash(chmod:*) Bash(perldoc:*)}, @READ_COMMANDS ] ),
                read_tools    => list_of( $TEXT, default => [ qw{Read Grep Glob}, ( map { "Bash(git $_:*)" } qw{log grep show diff blame status ls-files rev-parse} ),        'Bash(git reflog)', 'Bash(git reflog show:*)', @READ_COMMANDS ] ),
                test_tools    => list_of( $TEXT, default => [ qw{Bash(prove:*) Bash(perl:*) Bash(make:*) Bash(dzil:*) Bash(podchecker:*) Bash(perlcritic:*) Bash(perldoc:*)}, 'Bash(git worktree add:*)' ] ),
                extra_tools   => list_of($TEXT),
            }
        ),
        harness => section(
            {
                plugin             => { type => 'string', default => 'perl-slop' },
                plugin_repo        => { %$REPO, default => 'Troglodyne-Internet-Widgets/perl-slop-plugin' },
                marketplace        => { type => 'string', default => 'troglodyne-marketplace' },
                marketplace_repo   => { %$REPO, default => 'Troglodyne-Internet-Widgets/claude-plugins-marketplace' },
                required_workflows => list_of($TEXT),
                flavor             => { type => 'string', minLength => 1, default => 'troglodyne-compat' },
                standards          => { type => 'object', nullable  => 1, default => undef },
                markers            => list_of( $TEXT, default => [qw{dist.ini Makefile.PL Build.PL cpanfile}] ),
            }
        ),
        loccount => section(
            {
                bin          => { type => 'string', default => 'loccount' },
                timeout      => seconds(300),
                history_days => { type => 'integer', minimum => 1, default => 730 },
            }
        ),
        otel            => { type => 'object', additionalProperties => $TEXT, default => {} },
        system_prompts  => section( { map { $_ => $TEXT } @App::Clod::Budget::CLAUDE_TASKS } ),
        spoke_prompt    => { type => 'string',  nullable => 1, default => undef },
        follow_up_max   => { type => 'integer', minimum  => 0, default => 3 },
        create_repos    => { type => 'boolean', default  => 0 },
        keep_evidence   => { type => 'boolean', default  => 0 },
        restart_units   => list_of( { type => 'string', pattern => "$UNIT_RE" } ),
        local_lib       => { type => 'string', nullable => 1, default => undef },
        agent_lib       => { type => 'string', nullable => 1, default => undef },
        agent_own_lib   => { type => 'string', nullable => 1, default => undef },
        harness_lib     => { type => 'string', nullable => 1, default => undef },
        perlbrew_root   => { type => 'string', nullable => 1, default => undef },
        system_packages => {
            type                 => 'object',
            nullable             => 1,
            default              => undef,
            additionalProperties => 0,
            required             => [qw{packager installer}],
            properties           => {
                packager  => { type => 'string', enum    => [ sort keys %App::Clod::Packages::INSTALLED ] },
                installer => { type => 'string', pattern => "$ABSOLUTE_RE" },
            },
        },
    },
);

=func validate

Takes the raw hash and returns a new one, checked against C<%SCHEMA>, with the
defaults filled in.  Dies with every error that the schema reports, each at
the JSON pointer of its key, on a missing, unknown or malformed key.  The
caller's hash is not changed, and nothing in the result is shared with the
schema or with another result.

Returns HashRef, the checked configuration with its defaults.

    my $config = App::Clod::Config::validate($raw);

=cut

sub validate ($raw) {
    die "The configuration must be a hash\n" if ref $raw ne 'HASH';
    my $config    = Clone::clone($raw);
    my $validator = JSON::Validator::Schema::Troglodyne->new;
    $validator->coerce( { %{ $validator->coerce }, defaults => 1 } );
    my @errors = $validator->validate( $config, \%SCHEMA );
    die join( "\n", 'The configuration is not valid:', map { "  $_" } @errors ) . "\n"                                     if @errors;
    die "The configuration names no spokes and no spoke_orgs\n"                                                            if !@{ $config->{spokes} } && !@{ $config->{spoke_orgs} };
    die "create_repos needs spoke_orgs, because a repository is made in one of them, so that the sweep keeps it a spoke\n" if $config->{create_repos} && !@{ $config->{spoke_orgs} };
    die "github_oauth needs secrets, because the session cookie must be signed with a key that nobody can guess\n"         if $config->{github_oauth} && !@{ $config->{secrets} };

    $config = Clone::clone($config);
    $config->{minion}            //= "sqlite:$config->{workspace}/minion.db";
    $config->{bot_email}         //= "$config->{bot}\@users.noreply.github.com";
    $config->{evidence}          //= "$config->{workspace}/evidence";
    $config->{assets}            //= "$config->{workspace}/assets";
    $config->{agent_own_lib}     //= "$config->{workspace}/agent-own-lib" if $config->{agent_lib};
    $config->{conformance_cache} //= App::Clod::Harness::default_cache();
    $config->{harness_lib}       //= "$config->{workspace}/harness-lib" if $config->{agent_lib};
    $config->{perlbrew_root}     //= "$config->{workspace}/perlbrew"    if $config->{agent_lib};

    # By the names, without asking the disk, which may not hold either yet.
    my $cache     = Mojo::File->new( $config->{conformance_cache} )->to_abs->to_array;
    my $workspace = Mojo::File->new( $config->{workspace} )->to_abs->to_array;
    die "conformance_cache is in the workspace, which the account of run_as can write\n" if @$cache >= @$workspace && List::Util::all { $cache->[$_] eq $workspace->[$_] } 0 .. $#$workspace;
    $config->{harness}{standards} //= { git => "$config->{github_web}/$config->{harness}{plugin_repo}.git", path => 'skills/packaging-perl' };
    App::Clod::Harness::default_config( $config->{harness} );
    return $config;
}

=func uses_github

C<($config)>.  True when a person logs in to the page with GitHub, and so the
login of a request is a GitHub login: C<github_oauth> is set, and
C<auth> has no C<trusted_header>, which wins.

Returns Bool.

    my $github = App::Clod::Config::uses_github($config);

=cut

sub uses_github ($config) { return !!( $config->{github_oauth} && !$config->{auth}{trusted_header} ) }

1;

=head1 SYNOPSIS

    use 5.040;
    use App::Clod::Config;

    my $config = App::Clod::Config::validate(
        {
            bot       => 'our-bot',
            workspace => '/var/lib/clod',
            spokes    => ['Our-Org/repo-one'],
            auth      => { trusted_header => 'X-Remote-User' },
        }
    );

=head1 DESCRIPTION

F<clod.conf> is a perl hash, read by L<Mojolicious::Plugin::Config>.  This
module checks it against C<%SCHEMA>, an OpenAPI v3 schema for
L<JSON::Validator::Schema::Troglodyne>, which also holds every default.  It
dies on a configuration that cannot work, and on a key that the schema does
not name, which is how a misspelled key shows.  Secrets are never in it:
C<GH_TOKEN> and C<CLAUDE_CODE_OAUTH_TOKEN> come from the environment, and with
C<run_as> the token of claude comes from that account.

L<App::Clod/startup> validates the hash after the plugin has read it.  So two
things that the plugin does come first.  It merges a file for the mode of the
application, such as F<clod.production.conf>, if there is one.  It also loads
each Mojolicious plugin that a C<plugins> key names, before this module
refuses that key.

=head1 KEYS

=over

=item bot

The GitHub login of the bot user.  Required.

=item workspace

The directory for the Minion database, the clones and the worktrees.  Required.

=item auth

Either C<< { trusted_header => 'X-Remote-User' } >>, for a proxy that does the
authentication, or C<< { user => ..., password_sha256 => ...  } >> for HTTP
basic authentication.  C<password_sha256> is the SHA-256 of the password in
lowercase hex, as C<Digest::SHA::sha256_hex> gives it.  Required.  Basic
authentication is the fallback when C<github_oauth> is unset, and
C<trusted_header> wins over the login with GitHub.  See L</github_oauth>.

=item github_oauth

C<< { client_id => ..., client_secret => ... } >>.  Turns on the login with
GitHub: a visit without a session goes to F</login>, and the viewer is the
GitHub login in the session.  Default none, and then C<auth> decides, as it
always did.  C<trusted_header> wins when it is set.  The configuration dies
when this is set and C<secrets> is empty.

The key pair is that of a GitHub OAuth App, not of a GitHub App, because a
GitHub App gives tokens that expire, and the bot keeps no user token.  The
OAuth App needs the callback URL C<https://$domain/login/github/callback>,
where C<$domain> is the domain of the hub.  The login asks for no scope, because
the check of an organization uses the token of the bot, C<GH_TOKEN>, and not
that of the person.  So C<read:org> is not needed.

A login in C<authorized_users> may come in, and so may a user of C<owners>,
and a member of an organization of C<owners>.  GitHub answers the membership
with C<GET /orgs/$org/members/$login>.  Anyone else gets a 403 page that
names their login.  F</login> names the lists that apply.

=item secrets

A list of non-empty strings, for L<Mojolicious/secrets>: the first one signs
the session cookie, and the others still verify one, so a key can be rotated.
Default none.  Needed with C<github_oauth>, because without it Mojolicious
signs with the name of the application, which anyone can guess.

=item session_max_age

The seconds that a login with GitHub lasts, at least 60.  Default 3600.  A
session older than that goes back through GitHub, which asks again whether the
person may still come in, so that a person who left the organization loses
access.

=item spokes

The repositories that the bot works on, as C<Owner/Name>.  This list or
C<spoke_orgs> must name at least one.  C<spoke_sweep> asks GitHub for the
visibility of each one, and a repository that is not public is not a spoke.
The Overview tab names it.  A repository that GitHub answers 404 for stays a
spoke.

=item spoke_orgs

Organizations whose public repositories are spokes too, except forks and
archived ones.  C<spoke_sweep> lists them every fifteen minutes, so a new
repository becomes a spoke without a restart.  See
L<App::Clod::Tasks/spokes>.

=item authorized_users

The GitHub logins whose assignments, review requests and mentions the bot acts
on.  Everything else is marked read and left alone.
The Upstream tab lists the open pull requests that they wrote in
repositories that are not ours.

=item owners

The users and organizations whose repositories are ours.  A fix whose best
place is a repository outside this list goes back to a person.
The Upstream tab leaves out pull requests in their repositories.

=item evidence

The directory where each claude run writes its transcript, under its job and
attempt, as L<App::Clod::Evidence> describes.  The transcripts of a job stay
only when it fails, or finishes with something in C<blocked> or C<error>.
Default F<evidence> in the workspace.  The worker makes it mode 0700, so the
account of C<run_as>, which shares the group of the workspace, cannot read
it.  Put it where a rebuild of the host keeps it, beside the Minion
database, for the evidence to outlive the host.

=item keep_evidence

Whether the transcripts of a job stay also when it turned out fine.  Default
false.  L<App::Clod::Replica/evaluate> sets it, because the transcripts are
what an evaluation judges.

=item assets

The directory of the files of Bootstrap that the pages load, which
C<clod deps install> downloads, and the bot serves under F</assets>.  See
L<App::Clod::Assets>.  Default F<assets> in the workspace.  The files there are
mode 0644, so only the bot can change them.  The browser also checks the
stylesheets and the script against the hash in the page, so one that was
changed stops the page from drawing, and runs nothing.

=item conformance_cache

The directory where L<App::Clod::Harness> keeps the clones of the git sources
of the standards.  The worker runs git in each clone, and so runs what its
configuration and its hooks name.  So no other account may write there, and
L<App::Clod::Harness/conformance> makes it mode 0700.  Default the cache of
the account that runs the bot, as L<App::Clod::Harness/default_cache> finds
it.  A directory in the workspace dies, because the account of C<run_as> can
write the workspace, and so could replace the directory.

=item minion

The Minion SQLite connection string.  Default F<minion.db> in the workspace.

=item bot_email

The address for the bot's commits.  Default the GitHub no-reply address.

=item poll_interval

The least number of seconds between two inbox reads.  GitHub can ask for more
with C<X-Poll-Interval>, and the bot obeys.  0 means no wait of its own.
Default 60.

=item http_timeout

Seconds for each request to GitHub or MetaCPAN.  Default 30.

=item retention_days

How long Minion keeps finished jobs.  The budget figures and the history on the
page come from them.  Default 30.

=item claude

C<bin>, C<model>, C<timeout> in seconds, C<allowed_tools> for runs that change
a repository, C<read_tools> for runs that only read, and C<test_tools>, which
a review of a branch of the spoke gets after C<read_tools>.

The default C<allowed_tools> are the tools of the files and the Perl
programs that a spoke is built and checked with: C<Read>, C<Edit>, C<Write>,
C<Grep> and C<Glob>, and C<git>, C<prove>, C<perl>, C<dzil>, C<podchecker>,
C<perlcritic>, C<perltidy>, C<make>, C<strace>, C<gdb>, C<nytprofhtml>,
C<nytprofmerge>, C<clod-cpm>, C<chmod> and C<perldoc>, and the read-only
commands C<cat>, C<head>, C<tail>, C<wc>, C<ls>, C<grep>, C<cut>, C<tr>,
C<cmp>, C<diff>, C<stat>, C<jq>, C<du> and C<df>.  A hook of perl-slop asks
for C<du> and C<df> before a run copies a tree.  So a run can criticize and tidy the whole
tree, and not only what the hooks of a commit see.  It can trace or debug a program that a spoke
integrates with.  It can profile with C<perl -d:NYTProf> and read the profile,
and install a module into C<agent_own_lib>.  It can make a file that it adds
executable.  The default C<read_tools> are C<Read>, C<Grep> and C<Glob>, C<git
log>, C<git grep>, C<git show>, C<git diff>, C<git blame>, C<git status>,
C<git ls-files> and C<git rev-parse>, C<git reflog> alone or as C<git reflog
show>, and the same read-only commands.  A run that only reads does not get
C<perldoc>, because C<perldoc -d> writes a file, and it does not get
C<git reflog> with any arguments, because C<git reflog expire> and C<git
reflog delete> remove entries.  Neither default has C<sort>, C<uniq>,
C<sed>, C<awk> or C<find>, because each of them can write a file: C<sort -o>, C<uniq> with a second file, C<sed -i>, a redirection in
C<awk>, and C<find -delete>.

Claude Code can allow a read-only command such as C<tail> without a rule.  But
the rtk hook rewrites the command before the check: it makes C<rtk ls -l> of
C<ls -l>, and C<rtk read> of C<cat>, C<head> and C<tail>.  It does the same
to C<wc>, C<diff>, C<jq>, C<stat>, C<git status> and C<git log>.  No read-only
command of Claude Code has such a name.  Claude Code checks each
command of a pipe or a list on its own, so C<prove t/x.t 2E<gt>&1 | tail -6>
needs C<tail> to be allowed as well as C<prove>.  So the read-only commands get
a rule, and L<App::Clod::Claude/rtk_too> adds the rule for what rtk makes of
each.  They let a run read no more than C<Read> does, which reads any file that
the account can read.

C<run_as> is the account that every C<claude> run runs as, through C<sudo>.
Unset, claude runs as the worker, and can read the token of the bot in the
environment of the worker.  L<App::Clod::Claude/run_as> says what sudo must
allow, and L<App::Clod::Spoke/DESCRIPTION> what the workspace needs.  It is
an account name, so that sudo cannot take it for an option or a UID.  The
account brings its own C<CLAUDE_CODE_OAUTH_TOKEN>, usually through C<bin>, and
the worker then needs none.

The default C<test_tools> are C<prove>, C<perl>, C<make>, C<dzil>,
C<podchecker>, C<perlcritic> and C<perldoc>, and C<git worktree add>, with
which a review makes a copy of the base to run a new test against.  A review
gets them only for a pull request whose head is a branch of the spoke, and not
one from a fork, because they run the code of the branch.  They can write
files in the clone of the review, which the bot removes after the run.

C<extra_tools> is a list of Claude Code permission rules, such as
C<Bash(bin/provision:*)>, added to C<allowed_tools> of this installation.  So
the defaults stay, and only the runs that change a repository, C<spoke_fix>
and C<spoke_address>, get the rules.  They never reach C<read_tools> or
C<test_tools>, so triage, C<spoke_review> and C<reply> do not get them.  The bot runs unattended,
so a rule here is permission that no person confirms.  Default none.  A
program in a repository is better declared in F<clod.json> of that
repository, as L<App::Clod::Tasks/declared_rules> says, where a change to it
is reviewed with the repository.

=item harness

C<plugin>, C<plugin_repo>, C<marketplace>, C<marketplace_repo>,
C<required_workflows>, C<flavor>, C<standards> and C<markers>.  See
L<App::Clod::Harness>.

C<markers> are the files that make a spoke a Perl distribution.  The harness
scan checks only a spoke that has one of them, or a F<.conformance.yml>, at
the top of its default branch.  Default F<dist.ini>, F<Makefile.PL>,
F<Build.PL> and F<cpanfile>.

C<flavor> is the flavor of a spoke without a F<.conformance.yml>.  Default
C<troglodyne-compat>.  C<standards> is where that flavor comes from, as the
C<source> key of F<.conformance.yml> gives it: C<{ git, ref, path }> or
C<{ directory, path }>.  Default C<path> F<skills/packaging-perl> of the git
repository of C<plugin_repo> on C<github_web>.  The configuration dies when
the two do not make a valid F<.conformance.yml>.

=item loccount

C<bin>, the loccount program, default C<loccount>; C<timeout>, the seconds
for the count of one spoke, default 300; and C<history_days>, how many days
of counts the Code tab keeps for its trends, default 730.  See
L<App::Clod::Tasks/loc_sweep>.

=item system_prompts

Text to append to the system prompt of the C<claude> runs of a task, keyed by
the task: C<triage>, C<spoke_fix>, C<spoke_review>, C<spoke_address>,
C<sort_review> or C<reply>.  Use it for what every run of that task must know about this
installation, such as how to test a change.  Because F<clod.conf> is perl, a
value can be read from a file:

    system_prompts => { triage => Mojo::File->new('/etc/clod/triage.md')->slurp('UTF-8') },

Default none.

=item spoke_prompt

Text to append to the system prompt of every C<spoke_fix>, C<spoke_review>
and C<spoke_address> run, before the C<system_prompts> text of that task, if
it has one.  Use it for what every spoke run must know, such as how to test a
change on this installation.  Triage reads it too: its prompt says that this
is what each spoke run is told, so that the C<instructions> it writes for each
repository agree with it.  Default none.

=item tool_spokes

Repositories, as C<Owner/Name>, whose tools every spoke run can use, such as a
provisioner that builds a guest to test on.  Each C<spoke_fix>,
C<spoke_review> and C<spoke_address> run gets its own worktree of each one,
added to the run with C<--add-dir> and named in its prompt, and removed after
the run.  The worktree is at the branch of the nearest earlier job of the same
change that left one in that repository, else at its default branch.  A run in
a tool spoke gets no second copy of it.  Triage is told which they are, and to
put a change to one first in its plan.  For triage to plan a change to a tool
spoke, it must be a spoke too, in C<spokes> or in C<spoke_orgs>.  See
L<App::Clod::Tasks/in_worktree>.  Default none.

=item follow_up_max

How many follow-up issues one request may have the hub file, counted over
every job for the same issue or pull request.  An authorized user asks for one
in their own words, such as "file a follow-up issue about this", and the hub
files it in a spoke, assigned to that user.  0 turns it off.  Default 3.  It
needs no other switch: it makes no repository, and it writes only to spokes,
where the bot already opens pull requests.  See
L<App::Clod::Tasks/file_issues>.

=item create_repos

Whether triage may ask the hub to make a new repository.  Default false.

The hub makes it in one of the organizations of C<spoke_orgs>, so that the
sweep keeps it a spoke after the job that made it.  So the configuration dies
when this is true and C<spoke_orgs> is empty.  The token of the bot must be
allowed to make repositories there.

One request makes one repository at most, counted over every job for the same
issue or pull request.

Every repository that the hub makes is public, and the hub refuses a request
for a private one.  A bot that serves public and private repositories at once
can carry what is in a private one into a public one: into a prompt, a pull
request or a comment.  So an installation serves public repositories or
private ones, never both, and one that makes repositories serves public ones.
Nothing in the configuration changes that.  See L<App::Clod/CAVEATS>.

The release issue of each new repository is assigned to the person who asked
for the repository.  See L<App::Clod::Tasks/create_repo>.

=item restart_units

The systemd units of the bot, such as C<clod-example.test.service> and
C<clod-worker-example.test.service>, that L<App::Clod::Tasks/self_update>
restarts after it pulls new code, or upgrades the modules of
C<local_lib>.  Default none: then the dashboard says that
a person must restart them.  The service user must be allowed to run
C</usr/bin/systemctl restart --no-block $unit> with sudo and no password, for
each unit.
The clod recipe of trog-provisioner grants that, and fills this in.

=item local_lib

A local lib, such as F</opt/domains/example.test/perl5>, that the service user
owns and that comes first on the C<PERL5LIB> of the units.  Default none.
With one, L<App::Clod::Deps> keeps every module of the bot there:
L<App::Clod::Tasks/self_update> installs what a new version needs, and the
dashboard can upgrade what has a newer release, with no sudo.  The clod recipe
of trog-provisioner makes it, and fills this in.

=item agent_lib

A local lib, such as F</opt/domains/example.test/agent-perl5>, for the tools
of the agent: Perl::Critic and every policy of the critic profiles of the
standards, Perl::Tidy, Devel::NYTProf, Dist::Zilla::App::Command::podchecker
for C<dzil podchecker>, and Dist::Conformance for C<conformance check>.  The
agent gets no C<PERL5LIB> of the worker, so a tool that is not here comes from
the perl of the host, in whatever release the host has.  Default none.  With one, every
claude run gets it first on C<PERL5LIB> and its F<bin> first on C<PATH>, so
perlcritic in a spoke, and in its hooks, finds the policies that the
standards name.  L<App::Clod::Tasks/harness_fix> commits with it on
C<PERL5LIB> and C<PATH> too, after those of the worker.  C<clod deps install>
fills it, and the dashboard installs what it lacks and upgrades what has a
newer release, with no sudo and no provision.

The service user owns it, and the account of C<run_as> must be able to read
it and not to change it.  The clod recipe of trog-provisioner makes it so,
and fills this in.

=item agent_own_lib

A local lib that the agent installs into, with F<clod-cpm> in the bin of
C<agent_lib>, when a change needs a module that nothing installed.  It comes
after C<agent_lib> on C<PERL5LIB> and C<PATH>, so a module there cannot
replace a tool or a policy.  Default F<agent-own-lib> in the workspace when
there is an C<agent_lib>, because the account of C<run_as> can write there,
and none otherwise.  The worker never runs with it, because every run can
change what is in it.

=item harness_lib

A local lib that only the worker can write, for what a spoke needs for the
tests that its hooks run.  L<App::Clod::Tasks/harness_fix> installs there, and
commits with it after C<agent_lib> on C<PERL5LIB> and C<PATH>.  Default
F<harness-lib> in the workspace when there is an C<agent_lib>, and none
otherwise.  The worker makes it with no write for the group, and refuses it
when another account could change it, as L<App::Clod::Spoke/exposed> says.

=item perlbrew_root

A perlbrew root that only the worker can write, for the perl of the floor of
each spoke, the perl that the F<prereqs.yml> of the spoke requires.
L<App::Clod::Tasks/floor_perls> builds that perl there when the C<PATH> has no
perl of its series.  Before a run that changes a spoke,
L<App::Clod::Tasks/prepare_floor_perl> installs into it what the spoke needs.  The run may list the perls and test with them, and cannot
write them.  Default F<perlbrew> in the workspace when there is an
C<agent_lib>, and none otherwise.  The worker makes it with no write for the
group, and refuses it when another account could change it, as
L<App::Clod::Spoke/exposed> says.  The host needs C<perlbrew> on the C<PATH>
of the worker.

=item system_packages

C<< { packager => 'deb', installer => '/usr/local/sbin/clod-install-packages' } >>.
Default none, and then the bot neither reads what the spokes declare nor
shows it.  With it, L<App::Clod::Tasks/harness_scan> reads the
C<x_system_packages> of each spoke, from its default branch, and
L<App::Clod::Tasks/self_check> finds the packages of C<packager> that the
host lacks, and the tests of the dependencies that fail.  The dashboard shows
each spoke that needs packages, with a button that installs them.  See
L<App::Clod::Packages>.  The runs that change a repository can also run the
program of the C<test> of each dependency that their branch declares, with
any arguments, when the program is a file of the package of that dependency.
L<App::Clod::Tasks/declared_programs> gives every condition.  So this
configuration gives the runs permission that no person confirms, as
C<extra_tools> does, for each such program of a package that the host has.

C<packager> is the packager of the host, a key of
C<%App::Clod::Packages::INSTALLED>: C<deb> for now.  C<installer> is the
absolute path of a program that the service user may run with C<sudo -n> and
no password, as C<installer [--sources-file FILE] NAME...>.  FILE holds the
archives that the packages come from and the host does not have yet, one
JSON object on each line, as a source of
L<Dist::Conformance::Check::SystemPackages> resolves it.  It must add those
archives, refusing a key with another fingerprint, install the packages,
exit 0 when it did, print what the packager printed, and refuse a name that
is not a plain package name.  The clod recipe of trog-provisioner makes it, and fills this
in.

=item grafana_url

A dashboard of the telemetry of the runs, which the health page links to
next to Minion.  Default none, and then the page has no such link.  It must
be an C<http> or C<https> URL.  The clod recipe of trog-provisioner sets it to
the dashboard that its C<grafanaotel> recipe draws, when it sets C<otel>.

=item otel

Environment variables, such as C<OTEL_EXPORTER_OTLP_ENDPOINT>, for every
C<claude> run.  If it is not empty, C<CLAUDE_CODE_ENABLE_TELEMETRY=1> is set
too.

=back

=cut
