package App::Clod;

# ABSTRACT: Hub-and-spoke agent manager that keeps it simple

use 5.040;
use warnings FATAL => 'all';
use re '/aasx';
use Mojo::Base 'Mojolicious', -signatures;

use IPC::Run    ();
use Mojo::File  ();
use Mojo::Util  ();
use Digest::SHA ();
use File::ShareDir();
use Time::HiRes ();

use App::Clod::Assets();
use App::Clod::Config();
use App::Clod::Tasks();

my $DAY = 86_400;

=attr owner_types

A HashRef of the type of each account of C<owners> that GitHub named, by its
login folded to lower case: C<Organization> or C<User>.  The login page fills
it, and it lasts as long as the process.  GitHub can turn a user into an
organization, and a restart then learns the new type.

    my $type = $app->owner_types->{ fc 'Our-Org' };

=cut

has owner_types => sub { {} };

=func share_dir

Returns the F<share> directory as a L<Mojo::File>: the one beside F<lib> in a
checkout, else the installed one.

    my $prompts = App::Clod::share_dir()->child('prompts');

=cut

sub share_dir {
    my $file = Mojo::File->new(__FILE__)->to_abs;
    my $here = $file->dirname->dirname->sibling(q{share});
    return $here if -d $here->child('prompts');
    return Mojo::File->new( File::ShareDir::dist_dir('App-Clod') );
}

=func checkout

The git checkout that this code runs from, as a L<Mojo::File>: the directory
above F<lib>, if it holds F<.git>.  Undef for an installed distribution.

Returns a Mojo::File object or undef.

    my $dir = App::Clod::checkout() // die "This clod is not a git checkout\n";

=cut

sub checkout {
    my $file = Mojo::File->new(__FILE__)->to_abs;
    my $root = $file->dirname->dirname->dirname;
    return -e $root->child('.git') ? $root : undef;
}

=func running_commit

The commit that the L</checkout> is at, as C<{sha, short}>, or undef when this
code runs from no checkout, or git cannot say.  L</startup> asks once, so the
helper C<running> is the commit that the process loaded, and a pull changes it
only after a restart.

Returns HashRef or undef.

    my $commit = App::Clod::running_commit();
    say "running $commit->{short}" if $commit;

=cut

sub running_commit {
    my $dir = checkout() // return;
    my ( $sha, $err ) = ( q{}, q{} );
    IPC::Run::run( [ qw{git -C}, "$dir", qw{rev-parse HEAD} ], '<', \undef, '>', \$sha, '2>', \$err ) or return;
    chomp $sha;
    return { sha => $sha, short => substr $sha, 0, 7 };
}

=method startup

The Mojolicious entry point.  Mojolicious calls it once, from C<new>.

Returns nothing.  Dies when F<clod.conf> does not validate, as
L<App::Clod::Config/validate> dies.

    # What Mojolicious->new does with the new application:
    $app->startup;

=cut

sub startup ($self) {
    my $raw    = $self->plugin( Config => { file => $ENV{CLOD_CONFIG} // 'clod.conf', default => {} } );
    my $config = App::Clod::Config::validate($raw);
    Mojo::File->new( $config->{workspace} )->make_path;
    $self->config($config);
    $self->helper( clod_config => sub { $config } );
    my $running = running_commit();
    $self->helper( running => sub { $running } );
    $self->helper( viewer  => sub ($c) { viewer( $c, $config ) } );
    $self->helper( asset   => sub ( $c, $name ) { App::Clod::Assets::asset( $c, $config->{assets}, $name ) } );
    push @{ $self->commands->namespaces }, 'App::Clod::Command';

    # The cookie of a login with GitHub: signed with a key of ours, and not sent along with a post from another site.
    $self->secrets( $config->{secrets} ) if @{ $config->{secrets} };
    my $sessions = $self->sessions;
    $sessions->cookie_name('clod')->samesite('Lax')->default_expiration( $config->{session_max_age} );

    $self->renderer->paths( [ share_dir()->child('templates')->to_string ] );
    $self->plugin( Minion => { SQLite => $config->{minion} } );
    $self->minion->remove_after( $config->{retention_days} * $DAY );

    App::Clod::Tasks::register( $self, $config );
    App::Clod::Tasks::schedule( $self->minion );

    my $needs_header = sub ($c) {
        return 1 if ( $c->req->headers->header('X-Clod-Action') // q{} ) eq 'yes';
        $c->render( json => { error => 'an action needs the header X-Clod-Action: yes' }, status => 403 );
        return;
    };

    # Before the under of the login, so that the login page can load them.
    $self->routes->get('/assets/*file')->to( cb => sub ($c) { App::Clod::Assets::serve( $c, $config->{assets} ) } );

    if ( $config->{github_oauth} ) {
        $self->routes->get('/login')->to('login#page');
        $self->routes->get('/login/github')->to('login#start');
        $self->routes->get('/login/github/callback')->to('login#callback');
        my $logout = $self->routes->under( '/logout' => $needs_header );
        $logout->post('/')->to('login#logout');
    }

    my $authed = $self->routes->under( '/' => sub ($c) { return authorized( $c, $config ) } );
    $self->plugin( 'Minion::Admin' => { route => $authed->any('/minion'), return_to => '/' } );
    $authed->get('/')->to('dashboard#page');
    $authed->get('/api/overview')->to('dashboard#overview');
    $authed->get('/api/work')->to('dashboard#work');
    $authed->get('/api/harness')->to('dashboard#harness');
    $authed->get('/api/upstream')->to('dashboard#upstream');
    $authed->get('/api/releases')->to('dashboard#releases');
    $authed->get('/api/loc')->to('dashboard#loc');

    my $act = $authed->under( '/act' => $needs_header );
    $act->post('/jobs/:id/retry')->to('dashboard#retry');
    $act->post('/jobs/:id/ignore')->to('dashboard#ignore');
    $act->post('/harness/fix')->to('dashboard#harness_fix');
    $act->post('/self/update')->to('dashboard#self_update');
    $act->post('/plugins/update')->to('dashboard#plugin_update');
    $act->post('/deps/upgrade')->to('dashboard#deps_upgrade');
    $act->post('/packages/install')->to('dashboard#packages_install');
    return;
}

=func authorized

C<($c, $config)>.  True when the request passes the C<auth> configuration.
With C<trusted_header>, that is a non-empty trusted header.  Else, with
C<github_oauth>, it is a session of a login with GitHub that is younger than
C<session_max_age>.  Else it is HTTP basic credentials whose password hashes
to C<password_sha256>.

A request that fails gets a 401 in the two modes that name a header or a
password.  With C<github_oauth>, a page without a session goes to F</login>.  A
page with a session that is too old goes to F</login/github>, which asks GitHub
again.  Both clear the login from the session.  A request under F</api>, or one
that is not a GET, gets a 401 and no redirect, because a script cannot follow
it to GitHub.

Returns Bool.

    my $authed = $app->routes->under( '/' => sub ($c) { App::Clod::authorized( $c, $config ) } );

=cut

sub authorized ( $c, $config ) {
    my $auth = $config->{auth};
    my $who  = viewer( $c, $config );
    return 1 if defined $who && ( $auth->{trusted_header} || App::Clod::Config::uses_github($config) );
    if ( App::Clod::Config::uses_github($config) ) {
        my $session = $c->session;
        my $stale   = defined $session->{logged_in_at};
        delete @$session{qw{login avatar_url logged_in_at}};
        my $path = $c->req->url->path;
        if ( $c->req->method eq 'GET' && "$path" !~ m{\A/api/}sx ) {
            $c->redirect_to( $stale ? '/login/github' : '/login' );
            return;
        }
        $c->render( text => 'Authentication required', status => 401 );
        return;
    }
    if ( !$auth->{trusted_header} && defined $who ) {
        my $url      = $c->req->url->to_abs;
        my $password = ( split /:/, $url->userinfo, 2 )[1];
        return 1
          if Mojo::Util::secure_compare( $who,                                        $auth->{user} )
          && Mojo::Util::secure_compare( Digest::SHA::sha256_hex( $password // q{} ), $auth->{password_sha256} );
    }
    $c->res->headers->www_authenticate('Basic realm="clod"');
    $c->render( text => 'Authentication required', status => 401 );
    return;
}

=func session_login

C<($c, $config)>.  The GitHub login in the session of a login with GitHub, if
the session is younger than C<session_max_age>, by C<logged_in_at>.  The cookie
is signed, so a person cannot change that time.  Undef when
L<App::Clod::Config/uses_github> is false, when there is no session, and when
it is too old.

Returns Str or undef.

    my $login = App::Clod::session_login( $c, $config );

=cut

sub session_login ( $c, $config ) {
    return if !App::Clod::Config::uses_github($config);
    my $session = $c->session;
    my $at      = $session->{logged_in_at} // return;
    my $login   = $session->{login}        // return;
    return if $login eq q{} || Time::HiRes::time() - $at >= $config->{session_max_age};
    return $login;
}

=func viewer

C<($c, $config)>.  Who is logged in to the page.  With C<github_oauth>, it is
the GitHub login in the session, which L</session_login> gives, so it is the
login of a person that GitHub vouched for, and the C<by> of a job.  With
C<trusted_header>, it is the value of the header, and without either, the user
of the basic credentials.  Neither of those need be a GitHub login.  Undef when
L</authorized> would refuse the request.  The helper C<viewer> calls it with the
configuration.

Returns Str or undef.

    my $who = App::Clod::viewer( $c, $config ) // 'nobody';

=cut

sub viewer ( $c, $config ) {
    my $auth = $config->{auth};
    my $req  = $c->req;
    if ( my $header = $auth->{trusted_header} ) {
        my $who = $req->headers->header($header) // q{};
        return $who ne q{} ? $who : undef;
    }
    return session_login( $c, $config ) if App::Clod::Config::uses_github($config);
    my $userinfo = $req->url->to_abs->userinfo // return;
    return ( split /:/, $userinfo, 2 )[0];
}

1;

=head1 SYNOPSIS

    # clod.conf is a perl hash; see App::Clod::Config for every key.
    my $clod_conf = {
        bot              => 'our-bot',
        authorized_users => ['a-maintainer'],
        owners           => ['Our-Org'],
        spokes           => [ 'Our-Org/repo-one', 'Our-Org/repo-two' ],
        workspace        => '/var/lib/clod',
        auth             => { user => 'admin', password_sha256 => '...' },
    };

    # Or let people log in with GitHub: the key pair of an OAuth App, and
    # secrets that sign the session cookie.  auth is then only the fallback.
    $clod_conf->{github_oauth}    = { client_id => '...', client_secret => '...' };
    $clod_conf->{secrets}         = ['a long random string'];
    $clod_conf->{session_max_age} = 3600;

=head1 DESCRIPTION

An agent works best when it starts in the repository that it changes, because
that repository's CLAUDE.md, hooks and critic profile shape the work.  Many
fixes cross repositories.  App::Clod is a GitHub bot that plans across them and
then works inside each one.

It reads the bot user's notification inbox.  It acts on an item only when a
user in C<authorized_users> caused it.  An assignment to an issue becomes a
fix, a review request becomes a review, activity on the bot's own pull request
becomes work on the review comments, and a mention becomes a reply.  An
assignment to a pull request becomes work on the review comments if the pull
request is the bot's own, and a review if it is not.  A mention on a pull
request whose branch is in the repository itself, whoever opened it, is work
on the review comments too, and the bot pushes to that branch.  Only a mention
on a pull request from a fork becomes a reply, because the bot cannot push
there.

Work on the review comments needs a review comment or a comment of an
authorized user since the last comment of the bot.  On a pull request that a
person opened, only a comment that mentions the bot counts, and only a thread
that the bot is in or that mentions it.  If there is none, the bot makes no
job and changes nothing.  The bot leaves the description of such a pull
request as its author wrote it.

That work starts with a sort: one C<claude -p> run that can only read a
checkout of the branch.  It answers each review thread that asks a question in
that thread, and the plain comments in one comment, if none of them asks for a
change.  Only what asks for a change goes on to a run that can change the
branch.  So a question in a line comment gets an answer, and never a commit.
If the sort is not sure, it takes the comment for a request for a change, and
the run that makes changes answers it.

GitHub keeps one notification per issue or pull request, not one per comment.
Each new comment updates it, and its reason is the reason of the latest one.
Several comments that arrive while the work on a pull request waits to start
get no job of their own, because that work collects everything that was said
since the bot last answered.  A comment that arrives while that work runs gets
a job of its own.

Each fix and review starts with triage, and so does a review answer that the
sort finds needs a change in another spoke as well.  Triage is one
C<claude -p> run that can read every spoke and decides whether one
repository, several, or an upstream project that we do not own is the right
place for the change.  Then
one C<claude -p> run per repository does the work, inside a git clone of that
repository that is its own.  For a change across several repositories, Minion parents run
them in order, and each run gets the summaries of the runs before it.  The bot
pushes the branches, opens the pull requests and links them to each other and
to the issue.

How a spoke run tests a change is a matter of the installation, so
F<clod.conf> says it: C<spoke_prompt> is added to the system prompt of every
spoke run, and triage is told it too, so that its instructions agree.  The
tools for a test, such as a provisioner that builds a guest, can live in a
repository of their own, a tool spoke.  Each spoke run gets its own worktree of
each tool spoke, removed after the run, so that runs in parallel never share
one.  It is at the branch of an earlier spoke of the same change that changed
the tool spoke, so a run can test with a recipe that the run before it just
added.  C<extra_tools> allows the runs that change a repository to run those
tools.  See L<App::Clod::Config>.  A repository can also declare the programs
in it that those runs may run, in F<clod.json> at its top.  The bot reads it
from the default branch, so a declaration takes effect when a person merges
it.  L<App::Clod::Tasks/declared_rules> says what it may hold.  It can also
name, in C<cleanup>, the programs that remove what a run made outside its
worktree, such as a guest that a test built.  They run after every run, also a
run that failed, and the sweep of each half hour runs them for a run whose
worker was killed.  L<App::Clod::Tasks/clean_up> says how.

If the best fix is upstream, the bot changes nothing.  It assigns the issue to
the owner of the affected path in CODEOWNERS, or to the repository owner, and
explains why.  The bot never opens a pull request on a project that we do not
own.  To go on, that person runs claude in a clone of the upstream project,
with C<perl-slop:pull-requests>, opens the pull request there, and mentions the
bot on the issue with a link to it.  Nothing watches the upstream pull request
yet, so a change that our code needs after it merges is for a person to make.

If a site turns on C<create_repos>, an authorized user can ask the bot for a
new repository, in one of the organizations of C<spoke_orgs>.  Triage plans one
only when that user asked for it in their own words, which the bot checks
against what they wrote.  The worker makes it, public and with a first commit, as
the bot: the claude runs never hold a token.  The new repository is a spoke at
once, gets its spoke run like any other, and gets an issue for its first
release, assigned to the person who asked for it.  The bot never takes over a
repository that exists already.

An authorized user can also ask the bot to file a follow-up issue, such as
"file a follow-up issue about this and we will move on".  Triage plans it on
the same check of their own words, and the worker files it in a spoke,
assigned to that user, and links it where they asked.  If filing settles the
request, nothing else runs.  C<follow_up_max> caps how many one request may
file.

If triage or a spoke cannot go on without an answer from a person, the bot
changes nothing and does not guess.  It asks the question in a comment, assigns
the issue to the same person, and removes itself, so that the question reaches
that person's inbox.  On a pull request, that person is the author, or the
reviewer if the bot is the author.  The comment also mentions every team that
owns the path.  To go on, the person answers with a mention of the bot, or
assigns the bot again.  Only a person in C<authorized_users> can restart the
work.  A review or a reply to review comments asks its questions in the review
or the reply itself.

All state is in Minion.  A job's notes and result hold what it did, and
Minion::Admin under F</minion> shows them.

=head1 THE TWO PROCESSES

    GH_TOKEN=... CLOD_CONFIG=clod.conf clod daemon -l http://127.0.0.1:3000
    GH_TOKEN=... CLAUDE_CODE_OAUTH_TOKEN=... CLOD_CONFIG=clod.conf clod minion worker -j 2

=over

=item C<clod daemon>

Serves the health page at F</>, its JSON under F</api>, and Minion::Admin under
F</minion>, all behind the C<auth> configuration or the login with GitHub.  See
L</AUTHENTICATION>.  It also serves the files of Bootstrap under F</assets>,
without a login, so that the login page can load them too.

=item C<clod minion worker>

Runs the jobs.  The worker also enqueues the scheduled jobs that
L<App::Clod::Tasks/schedule> lists, such as the inbox poll, the harness scan
and the sweeps.

=back

Both read the configuration from C<CLOD_CONFIG>, or F<clod.conf> in the
application home.  The tokens come only from the environment: C<GH_TOKEN> for
GitHub and C<CLAUDE_CODE_OAUTH_TOKEN> for Claude Code.  The login with GitHub
is the exception.  Its C<secrets> and C<github_oauth> are in F<clod.conf>, so
that file must be readable by the service user alone.  With C<run_as>, the
account that claude runs as brings its own token: see
L<App::Clod::Claude/run_as>.

=head1 AUTHENTICATION

The page has three modes.  C<trusted_header> is for a hub behind a proxy that
logs people in.  If it is set, it wins over the others.  C<github_oauth> is the
login with GitHub.  Basic authentication, with C<user> and C<password_sha256>,
is the fallback when C<github_oauth> is unset.

With C<github_oauth>, a visit with no session goes to F</login>.  That page has
a button, Log in with GitHub, and says who may come in.  A login in
C<authorized_users> may, and so may a user of C<owners>, and a member of an
organization of C<owners>.  The page names the organizations and the users.
The button goes to GitHub with a random C<state>.  The callback,
F</login/github/callback>, checks the C<state> once.  It trades
the code for a token, and reads the login and the avatar of the person.  It
keeps the login, the avatar and the time in the signed cookie of the session,
and never keeps the token.  The membership check uses the token of the bot, so
the login asks for no scope.  Anyone who may not come in gets a 403 page that
names their login.

A session older than C<session_max_age> goes back through GitHub, which makes
sure of the membership again.  The cookie is named C<clod> and has
C<SameSite=Lax>.  The Logout button posts to F</logout> with the header
C<X-Clod-Action>.  It posts, so that an image on another site cannot log a
person out.

Make an OAuth App, and not a GitHub App, because a GitHub App has tokens that
expire, and this login keeps none.  Give it the callback URL
C<https://$domain/login/github/callback>, where C<$domain> is the domain of the
hub.  Put its client id and secret in C<github_oauth>.

The avatar loads from C<avatars.githubusercontent.com>.  The page has no
Content Security Policy.  If you add one, its C<img-src> must allow that host.

=head1 WHEN A TOKEN STOPS WORKING

If GitHub or Claude refuses its token with a 401, the bot is in an outage.  The
jobs do not fail one after another.  A GitHub outage holds all work, and a
Claude outage holds the work that runs C<claude>.  Each held job waits ten
minutes, and then the next job tries the token again.  The Overview tab names
the outage first.  After you replace the token in the environment and restart
both processes, the work starts again within ten minutes.  See
L<App::Clod::Outage>.

=head1 WHAT THE HOST NEEDS

=over

=item *

C<git> and the C<claude> program, signed in through C<CLAUDE_CODE_OAUTH_TOKEN>.

=item *

The tools that the hooks of each spoke run, such as perltidy, perlcritic with
its policies, and tests-covering.  The bot installs each spoke's own
F<git-hooks>, so a commit in a worktree fails when a tool is missing.

=item *

A bot account with write access to every spoke, and a classic token with the
C<repo> and C<notifications> scopes.  The Overview tab names a missing scope.
For C<create_repos>, the account must also be allowed to make repositories in
each organization of C<spoke_orgs>.

=back

=head1 THE HEALTH PAGE

=over

=item Overview

Jobs by state, the Claude Code quota used in the five-hour and seven-day
windows, and the action items: an outage, a marketplace pin older than the
plugin, failed jobs, harness checks that fail, token scopes that are missing,
an inbox that waits because no repository is a spoke, upstream pull
requests that conflict, distributions whose work is not on CPAN, and spokes
whose line count failed.

Some action items have a button, which settles them from the page:

=over

=item * Retry, on a failed job, queues it again, as F</minion> does.

=item * Ignore, on a failed job, takes it off the action items.  The job
stays failed in F</minion>.

=item * Fix, on a spoke that fails harness checks, queues
L<App::Clod::Tasks/harness_fix>.  That job runs the update of the standards
on a new branch, and opens a pull request for what it changed, with an issue
that it closes.  What the update leaves for a person, such as code that a new
critic policy flags, goes to a claude run.

=item * Update, when the bot is out of date, queues
L<App::Clod::Tasks/self_update>.  The bot is out of date when its checkout is
behind its upstream, or when it runs another commit than its checkout has.
L<App::Clod::Tasks/self_check> finds that out every half hour.

=item * Update plugins, when a plugin of the account that claude runs as is
behind its marketplace, queues L<App::Clod::Tasks/plugin_update>.

=item * Upgrade modules, when a Perl module in C<local_lib> has a newer
release on CPAN, queues L<App::Clod::Tasks/deps_upgrade>, which upgrades them
there and restarts the bot.

=item * Install packages, when a spoke declares system packages that the host
lacks, queues L<App::Clod::Tasks/packages_install>, which installs them with
the C<installer> of C<system_packages>.  See L<App::Clod::Packages>.  A host that
is built again needs no click: the provisioner queues
L<App::Clod::Tasks/packages_restore>, which queues the same install for
each spoke.

=item * Install and resume, when a pull request of the bot needs system
packages that the host lacks, installs them, as Install packages does, and
then queues the work on that pull request again.  The bot reads such a
declaration from its own branch, so a change that adds a dependency can be
tested before it merges.  A run that needs a package that the host lacks
declares it, runs the tests, and commits.  The bot then opens the pull
request as a draft, or makes it one, and does not fail the job.  After the
install, the run finishes the work and runs the tests again, and the bot
makes the pull request ready for review.  Ignore takes the item off the
list.

Before it installs anything, the button shows the packages and the archives,
and a link to the change of F<metamerge.yml> in the pull request.  Read that
change before you confirm.  Nobody reviewed that branch, and the bot wrote
it from the text of an issue.  The install runs as root, and an archive that
it adds is trusted for every package of the host from then on.  See
L<App::Clod::Tasks/branch_packages>.

=back

The page and the login page load Bootstrap and its icons from the bot itself,
under F</assets>, with a C<Cache-Control> of a year, because the path of each
file holds its version.  C<clod deps install> downloads them at setup.  Until
it has, the pages load them from the CDN, and an action item says so.  See
L<App::Clod::Assets>.

The header of the page shows the short sha of the commit that the page runs.
With the login with GitHub, it also shows the avatar of the person, with their
login as its text, and a Logout button.

The buttons post to F</act>, which takes a request only with the header
C<X-Clod-Action: yes>.  A browser sends the credentials of the page with a
form that another site posts, but it sends no such header for another site.

=item Work

The items in progress with their repositories and pull requests, the items in
the queue, and the open issues assigned to the bot that no job has yet.

=item Harness

For each spoke, its flavor and the result of each check of that flavor.  A
spoke without a F<.conformance.yml> shows the default flavor, marked
"(default)".  See L<App::Clod::Harness>.

=item Upstream

The open pull requests that the C<authorized_users> wrote in repositories
that are not ours, with their merge state, review decision and checks.  A
repository is ours when its owner is in C<owners> or C<spoke_orgs>, or owns a
spoke.  The ones that conflict with their base come first, marked as needing a
rebase, and the Overview tab counts them.  It also shows when the sweep last
ran, and the users whose search failed.  See
L<App::Clod::Tasks/upstream_sweep>.

=item Releases

The Perl distributions among the spokes whose work is not all on CPAN: a
distribution that was never released, a version that was raised and not
uploaded, and a released version with commits after its tag, which it lists.
A released version without a tag, or a F<dist.ini> that sets no version, is
listed too, because the sweep cannot tell.  The Overview tab counts them.  It
also shows when the sweep last ran, and the spokes whose check failed.  See
L<App::Clod::Tasks/release_sweep>.

=item Code

How big each spoke is, as loccount counts it: the physical and the logical
source lines, the files, the languages, and the COCOMO II estimate of what it
would cost to write, with a line of how the lines changed over the days that
the sweep kept.  The whole of the spokes is the first row.  It also shows when
the sweep last ran, the spokes whose count failed, and the spokes that have no
reference worktree yet, which the sweep cannot count.  See
L<App::Clod::Tasks/loc_sweep>.

=back

=head1 CAVEATS

The bot account must be used by App::Clod alone.  App::Clod knows what it has
answered by the login of the bot, and what is new by which of the bot's
notifications are unread.  Anything else that uses the same account changes
both:

=over

=item *

A comment by the account from another program, or from a person signed in as
the bot, counts as an answer of the bot.  Every comment before it then counts
as answered, and so does each review thread whose last message it is.

=item *

Anything that marks the account's notifications read hides them from the
poll, which reads only unread ones.  That includes a person who opens them on
GitHub while signed in as the bot.

=item *

An assignment or a review request made by the account has the bot as its
actor, and the bot is not an authorized user, so the poll ignores it.

=back

One installation must serve public repositories or private ones, never both.
Triage reads every spoke, and a spoke run reads its tool spokes and the
summaries of the spokes before it.  So what a private repository holds can
reach a prompt about a public one, and from there a public pull request or
comment.  Run a second installation, with a bot account of its own, for
private repositories.  For the same reason C<create_repos> makes public
repositories only, and the bot refuses a request for a private one.  The
spoke sweep drops a repository of C<spokes> that GitHub reports as not public,
and the Overview tab names it.  It cannot drop a private repository that the
token cannot see, because GitHub answers 404 for it, and such a repository
stays a spoke.

An edit to a comment that the bot has already answered is not seen.  GitHub
sends no notification for an edit, and the comment keeps its place before the
answer.  To change a request, add a comment.

=head1 SEE ALSO

L<App::Clod::Assets>
L<App::Clod::Config>
L<App::Clod::Tasks>
L<App::Clod::Harness>
L<Minion>

=cut
