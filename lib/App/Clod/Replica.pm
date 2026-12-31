package App::Clod::Replica;

# ABSTRACT: Build the image of a host of the bot, to run a job of a checkout in a container

use 5.040;
no autovivification;
use warnings FATAL => 'all';
use re '/aasx';

use Config           ();
use Cpanel::JSON::XS ();
use File::Temp       ();
use List::Util       ();
use Mojo::Collection ();
use Mojo::Date       ();
use Mojo::File       ();
use Mojo::JSON       ();
use Mojo::Util       ();
use Test2::Compare   ();

use App::Clod           ();
use App::Clod::Deps     ();
use App::Clod::Evidence ();
use App::Clod::Spoke    ();
use App::Clod::Tasks    ();

# podman, found on the PATH.  A test points it at a fake.  This is the CLI and
# not the REST API, because the API needs a podman service running as the
# account, and the CLI needs nothing.
our @PODMAN = ('podman');

# The name of the image.
our $IMAGE = 'localhost/clod-replica';

# Seconds that a build may take: apt and install_needed fetch from the network.
our $TIMEOUT = 1800;

# Seconds that the jobs of a fixture may take, from the first to the last.
our $JOB_TIMEOUT = 3600;

# The keys of clod.conf that a fixture keeps: what decides what a job does,
# and no secret, and no path or URL of the host.
our @FIXTURE_KEYS = qw{spokes spoke_orgs tool_spokes authorized_users owners follow_up_max create_repos harness system_prompts spoke_prompt};

# The notes that the worker writes about one run of a job, which a fixture
# drops.  The other notes are what a retry of the job resumes from.
our @RUN_NOTES = qw{minion_pid progress log outage};

# The encoder of the files of a fixture.  It has no utf8, because the
# transcripts are the bytes of their files, and it keeps them as they are.
my $JSON = Cpanel::JSON::XS->new->canonical->pretty;

# Waits until systemd in the container runs.  A command run before systemd has
# made its socket cannot connect to the bus, and does not wait.
our @RUNNING = ( qw{sh -c}, 'until [ -S /run/systemd/private ]; do sleep 0.2; done; systemctl is-system-running --wait' );

# A command as the worker unit runs it: its account, umask, directory and
# environment.
our @AS_WORKER = (
    qw{systemd-run --pipe --wait --quiet -p User=clod -p UMask=0007 -p WorkingDirectory=/opt/replica/App-Clod},
    map { ( '-E', $_ ) } qw{CLOD_CONFIG=/opt/replica/clod.conf HOME=/opt/replica PERL5LIB=/opt/replica/perl5/lib/perl5 PATH=/opt/replica/perl5/bin:/opt/replica/perl/bin:/usr/bin:/bin}
);

# As root in the container: the fixture, where the worker and the agent can
# write it, and the clod.conf of the image with the config of the fixture.
my $SETUP = <<'EOF';
cp -R /fixture /opt/replica/fixture
mkdir -p /opt/replica/fixture/remote
cp -R /remote/. /opt/replica/fixture/remote/
chown -R clod:clod-agent /opt/replica/fixture
chmod -R u+rwX,g+rwX,o-rwx /opt/replica/fixture
find /opt/replica/fixture -type d -exec chmod g+s {} +
PERL5LIB=/opt/replica/perl5/lib/perl5 /opt/replica/perl/bin/perl -MMojo::File -MMojo::JSON -MMojo::Util -e '
    my $conf = Mojo::File->new(q{/opt/replica/clod.conf});
    my $base = do "$conf" or die "$conf: $@ $!";
    my $more = Mojo::JSON::decode_json( Mojo::File->new(q{/opt/replica/fixture/job.json})->slurp )->{config} // {};
    $conf->spew( Mojo::Util::dumper( { %$base, %$more } ) );
'
EOF

# As the worker: remove the schedules, which each load of the app makes, so
# that no sweep keeps a job left to run, then queue each job of prior in the
# fixture, then its job, each when no job is left to run, and print each job
# as JSON, on the last line.
# JOB_TIMEOUT is replaced with $JOB_TIMEOUT, because clod eval keeps its own
# arguments in @ARGV.
my $WAIT = <<'EOF';
my $job = Mojo::JSON::decode_json( Mojo::File->new(q{/opt/replica/fixture/job.json})->slurp );
my $minion = app->minion;
require App::Clod::Replica;
App::Clod::Replica::unschedule_all($minion);
my $deadline = time + JOB_TIMEOUT;
for my $next ( @{ $job->{prior} // [] }, $job ) {
    $minion->enqueue( $next->{task}, $next->{args} // [], $next->{options} // {} );
    while ( $minion->stats->{active_jobs} + $minion->stats->{inactive_jobs} ) {
        die "The jobs did not finish in JOB_TIMEOUT seconds\n" if time > $deadline;
        sleep 1;
    }
}
my $jobs = $minion->jobs;
my @all;
while ( my $info = $jobs->next ) { unshift @all, $info }
say Mojo::JSON::encode_json( \@all );
EOF

# As root in the container, for evaluate: the Claude token from the standard
# input, where only the agent can read it, as the clod recipe keeps it.
our $TOKEN = 'umask 0377; cat > /opt/replica/agents/clod-agent/.claude-token; chown clod-agent:clod-agent /opt/replica/agents/clod-agent/.claude-token';

# A command as the agent, in its home, without the git configuration of the
# system, whose insteadOf would take the marketplaces of the plugins from the
# remote of the fixture.
our @AS_AGENT = qw{setpriv --reuid clod-agent --regid clod-agent --init-groups env HOME=/opt/replica/agents/clod-agent GIT_CONFIG_NOSYSTEM=1 PATH=/usr/local/bin:/usr/bin:/bin};

# As root in the container, for evaluate: the files of the home of the agent
# from the fixture, the sources of the marketplaces that its settings declare
# into /tmp/marketplaces, the plugins that they enable into /tmp/plugins, and
# a clod.conf whose claude is the wrapper that reads the token, with the model
# of REPLICA_MODEL, the perlbrew root of REPLICA_PERLBREW when it is set, and
# that keeps the evidence of every job.
my $AGENT = <<'EOF';
if [ -d /fixture/agent ]; then cp -R /fixture/agent/. /opt/replica/agents/clod-agent/; fi
chown -R clod-agent:clod-agent /opt/replica/agents/clod-agent
PERL5LIB=/opt/replica/perl5/lib/perl5 /opt/replica/perl/bin/perl -MMojo::File -MMojo::JSON -e '
    my $file = Mojo::File->new(q{/opt/replica/agents/clod-agent/.claude/settings.json});
    my $settings = -e $file ? Mojo::JSON::decode_json( $file->slurp ) : {};
    my $plugins  = $settings->{enabledPlugins} // {};
    my $markets  = $settings->{extraKnownMarketplaces} // {};
    my @sources  = map { my $s = $markets->{$_}{source} // {}; $s->{repo} // $s->{url} // $s->{path} // () } sort keys %$markets;
    Mojo::File->new(q{/tmp/marketplaces})->spew( join q{}, map { "$_\n" } @sources );
    print map { "$_\n" } grep { $plugins->{$_} } sort keys %$plugins;
' > /tmp/plugins
PERL5LIB=/opt/replica/perl5/lib/perl5 /opt/replica/perl/bin/perl -MMojo::File -MMojo::Util -e '
    my $conf = Mojo::File->new(q{/opt/replica/clod.conf});
    my $base = do "$conf" or die "$conf: $@ $!";
    my $model = $ENV{REPLICA_MODEL};
    $base->{claude} = { %{ $base->{claude} // {} }, bin => q{/opt/replica/clod-claude.sh}, length $model ? ( model => $model ) : () };
    $base->{keep_evidence} = 1;
    $base->{perlbrew_root} = $ENV{REPLICA_PERLBREW} if length $ENV{REPLICA_PERLBREW};
    $conf->spew( Mojo::Util::dumper($base) );
'
EOF

# As root in the container, for evaluate: the root of perlbrew $1 at the path
# where its perls were built, because their @INC names that path, with each
# perl that evaluate mounted under /opt/replica/floor-perls, and the cpanm of
# the perl of the worker in its bin, where perlbrew install-cpanm puts one.
# The worker owns it and the agent may only read it, as prepare_floor_perl of
# App::Clod::Tasks requires.  Its directories are setgid, as the workspace of
# the host is, so what the worker installs into a perl keeps that group.
my $PERLS = <<'EOF';
root=$1
shift
mkdir -p "$root/perls" "$root/bin"
for name; do cp -a "/opt/replica/floor-perls/$name" "$root/perls/$name"; done
if [ -e /opt/replica/perl/bin/cpanm ]; then cp /opt/replica/perl/bin/cpanm "$root/bin/cpanm"; fi
chown -R clod:clod-agent "$root"
chmod -R g-w,o-rwx "$root"
find "$root" -type d -exec chmod g+s {} +
EOF

=func build

C<($checkout)>.  Builds the image C<$IMAGE> from F<share/replica> and a clone
of the git checkout C<$checkout>, default L<App::Clod/checkout>.  The clone
has what C<$checkout> committed, on the branch that it has checked out, and
nothing that it did not commit.  git reads the checkout through an
C<upload-pack> that trusts it, as L<App::Clod::Spoke/upload_pack> gives it,
so an account can build from a checkout that another account owns, such as
the agent from the checkout of the bot.  The build mounts the perl that runs this,
read-only, at the same path, and so must each container of the image.  So the
host and the image share one perl, and the image installs into its own local
lib only what the clone needs and that perl lacks.

Returns Str, what podman printed.  Dies when there is no checkout, and as
L<App::Clod::Deps/run> dies when git or podman fails.

    print App::Clod::Replica::build();

=cut

sub build ( $checkout = App::Clod::checkout() ) {
    die "There is no checkout to build the replica from\n" if !defined $checkout;
    my $context = File::Temp->newdir;
    my $upload  = App::Clod::Spoke::upload_pack( App::Clod::Spoke::git_dir("$checkout") );
    App::Clod::Deps::run( {}, qw{git clone --quiet --no-local -u}, $upload, "$checkout", "$context/App-Clod" );
    for my $file ( App::Clod::share_dir()->child('replica')->list->each ) {
        $file->copy_to("$context");
    }
    my $perl = $Config::Config{prefix};
    return App::Clod::Deps::run( { merge => 1, timeout => $TIMEOUT }, @PODMAN, 'build', '--volume', "$perl:$perl:ro", '--build-arg', "PERL_PREFIX=$perl", '--tag', $IMAGE, "$context" );
}

=func run

C<($fixture)>.  Runs the job of the fixture C<$fixture>, a directory, in a
container of the image C<$IMAGE>, as L</build> made it, and removes the
container.  A container that podman cannot remove in C<$TIMEOUT> seconds is a
warning, and the result of the jobs still comes back.  The fixture holds:

=over

=item F<job.json>

C<task>, C<args> and C<options>, as L<Minion/enqueue> takes them, and
C<config>, the keys of F<clod.conf> to replace, such as C<spokes>.  It can
also have C<repos>, as L</pinned> takes them, for the repositories to clone
from their hosts before the container starts, and C<prior>, a list of jobs,
each with C<task>, C<args> and C<options>.  Each job of C<prior> runs, with
each job that it queues, until no job is left to run, in order, before the
job of the fixture.  So C<prior> makes the state of the host that the job
met, such as a directory that an earlier job made.  L</fixture> writes
all but C<prior>.
=item F<github.json>

The state of L<Test::Clod::FakeGitHub>, which answers at the C<github_api>
of the replica.

=item F<claude.json>

The runs of F<t/bin/fake-claude>, one for each run of claude, in order, as
its C<FAKE_CLAUDE_SCRIPT> says.

=item F<remote>

The bare repositories that the C<github_web> of the replica names, as
F<Owner/Name.git>.  The clones of C<repos> go beside them, and replace one
of the same name.

=back

The container has no network but its own loopback, so the job reaches no
host but the fakes.  Returns a hash: C<jobs>, the info of each job, the
first first, as L<Minion::Job/info> gives it; C<calls>, each call to the
fake GitHub that changed something, as C<[ $what, $path, $json ]>; and
C<repos>, the commit of each clone of C<repos>, as L</pinned> returns them.
Dies as L</pinned> dies, as L<App::Clod::Deps/run> dies when podman fails,
and when the jobs do not finish in C<$JOB_TIMEOUT> seconds.

    my $replay = App::Clod::Replica::run('t/data/jobs/harness_fix');
    say $_->{state} for @{ $replay->{jobs} };

=cut

sub run ($fixture) {
    return in_container(
        $fixture,
        [qw{--network none}],
        undef,
        sub ( $name, $podman, $job ) { return jobs_of( $name, $podman, $JOB_TIMEOUT ) },
    );
}

=func evaluate

C<($fixture, $out, \%how)>.  Runs the job of the fixture C<$fixture> as
L</run> does, but with the real C<claude> in place of the fake, so that a
change of the bot can be judged by what an agent does with it.  C<%how> has:

=over

=item token

The Claude token of the agent.  It reaches the container on the standard
input of C<podman exec>, and never in an argument list or an environment,
and goes to F<.claude-token> of the agent, mode 0400.  There
F<clod-claude.sh> of F<share/replica> reads it, as the wrapper of the clod
recipe of trog-provisioner reads it on the host.  Required.

=item programs

The paths of the programs that the agent runs and the image lacks, such as
C<claude> and C<rtk>.  Each goes, read-only, into F</usr/local/bin> of the
container, under the name of the path.  Each must run on Ubuntu with no
other file of the host, as a single binary does.

=item model

The C<model> of C<claude> in F<clod.conf>, or undef for the default.

=item timeout

Seconds that the jobs may take, default C<$JOB_TIMEOUT>.

=item perls

The paths of perls of perlbrew on the host, such as
F<~/perl5/perlbrew/perls/perl-5.40.2>, for the floor of a spoke.  Each must
be in the F<perls> directory of one perlbrew root, as its C<prefix> names it.
Each goes, read-only, into the container, and a copy that the worker owns goes
to the same path there, as C<perlbrew_root> in F<clod.conf>.  So
L<App::Clod::Tasks/prepare_floor_perl> finds the perl built and builds none.
The container cannot download the source of a perl, so it cannot build one.

=item keep

True to leave the container running after the jobs, for a person to look at
what they left, and to put its name in C<container> of the result.  Remove it
with C<podman rm --force>.

=back

The fixture is as L</run> takes it, without F<claude.json>.  It can also have
F<agent>, the files of the home of the agent, such as
F<.claude/settings.json>, as L<Provisioner::Recipe::claude> installs them.
Before the jobs run, claude adds each marketplace that those settings declare,
because C<claude plugin install> does not, and installs each plugin that they
enable, for the agent.  The container has the network, because claude needs the API.
GitHub is still the fake, and git still takes each URL of GitHub from the
remote of the fixture, so no job reaches GitHub.

After the jobs, C<$out>, which must be missing or empty, gets three things:
F<remote>, the bare repositories as the jobs left them, with each branch that
they pushed; F<evidence>, the transcript of each run of claude, as
L<App::Clod::Evidence> writes it; and F<result.json>, the hash that this
returns.  That is the hash of L</run>, with C<claude>, what
C<claude --version> printed in the container.  Dies as L</run> dies, and when
C<token> is empty or C<$out> is not empty.  When the jobs fail, F<remote> and
F<evidence> are still copied out.

    my $result = App::Clod::Replica::evaluate( 't/data/evals/harness_fix', '/bogus/out', { token => $token, programs => ['/bogus/bin/claude'] } );

=cut

sub evaluate ( $fixture, $out, $how ) {
    my $token = $how->{token} // q{};
    die "There is no Claude token\n" if $token eq q{};
    $out = Mojo::File->new($out);
    die "$out is not empty\n" if -e $out && $out->list( { dir => 1, hidden => 1 } )->size;
    $out->make_path;
    my ( $root, @perls ) = floor_perls( @{ $how->{perls} // [] } );
    my @programs = map { ( '--volume', "$_->[1]:/opt/replica/floor-perls/$_->[0]:ro" ) } @perls;
    for my $program ( @{ $how->{programs} // [] } ) {
        my $path = Mojo::File->new($program);
        push @programs, '--volume', $path->realpath . ':/usr/local/bin/' . $path->basename . ':ro';
    }
    my $result = in_container(
        $fixture,
        \@programs,
        $how->{keep},
        sub ( $name, $podman, $job ) {
            $podman->( { stdin => $token }, qw{exec -i}, $name, qw{sh -ec}, $TOKEN );
            $podman->( {}, 'exec',      $name,                                       qw{sh -ec}, $PERLS,                                 'sh',  $root,      map { $_->[0] } @perls ) if @perls;
            $podman->( {}, qw{exec -e}, 'REPLICA_MODEL=' . ( $how->{model} // q{} ), '-e',       'REPLICA_PERLBREW=' . ( $root // q{} ), $name, qw{sh -ec}, $AGENT );
            for my $market ( grep { m{\S} } split m{\n}, $podman->( {}, 'exec', $name, qw{cat /tmp/marketplaces} ) ) {
                $podman->( { timeout => $TIMEOUT }, 'exec', $name, @AS_AGENT, qw{claude plugin marketplace add}, $market );
            }
            for my $plugin ( grep { m{\S} } split m{\n}, $podman->( {}, 'exec', $name, qw{cat /tmp/plugins} ) ) {
                $podman->( { timeout => $TIMEOUT }, 'exec', $name, @AS_AGENT, qw{claude plugin install}, $plugin );
            }
            my $version = $podman->( {}, 'exec', $name, @AS_AGENT, qw{claude --version} );
            chomp $version;
            my $jobs  = eval { jobs_of( $name, $podman, $how->{timeout} // $JOB_TIMEOUT ) };
            my $error = $@;
            $podman->( {}, 'cp',   "$name:/opt/replica/fixture/remote",      "$out/remote" );
            $podman->( {}, 'exec', $name,                                    qw{mkdir -p /opt/replica/clod-state/evidence} );
            $podman->( {}, 'cp',   "$name:/opt/replica/clod-state/evidence", "$out/evidence" );
            die $error if !$jobs;
            return { %$jobs, claude => $version };
        },
    );
    $out->child('result.json')->spew( $JSON->encode($result) );
    return $result;
}

# The perlbrew root of the perls of perlbrew @paths, as the prefix of each
# names it, then a pair for each: its name and its path.  Nothing for no path.
# Dies when one is not in the perls directory of a root, or when two are in
# different roots.
sub floor_perls (@paths) {
    my ( $root, @perls );
    for my $path (@paths) {
        my $prefix = Mojo::File->new( App::Clod::Deps::run( {}, "$path/bin/perl", '-MConfig', '-e', 'print $Config{prefix}' ) );
        die "$path is not a perl of perlbrew, because its prefix $prefix is not in a perls directory\n" if $prefix->dirname->basename ne 'perls';
        my $its = $prefix->dirname->dirname->to_string;
        die "$path is in the perlbrew root $its, and another perl is in $root\n" if defined $root && $root ne $its;
        $root = $its;
        push @perls, [ $prefix->basename, "$path" ];
    }
    return if !@perls;
    return ( $root, @perls );
}

# Runs $body in a container of the image for the fixture $fixture, with the
# arguments @$run of podman run, after the setup that each job needs, and
# removes the container whatever $body dies of, unless $keep is true, when the
# result names it in container.  $body gets the name of the
# container, the podman to run and the job of the fixture.  Returns what $body
# returns, with repos, the commits of the repos of the fixture.
sub in_container ( $fixture, $run, $keep, $body ) {
    $fixture = Mojo::File->new($fixture)->to_abs;
    die "There is no job in $fixture\n" if !-e "$fixture/job.json";
    my $job    = Mojo::JSON::decode_json( $fixture->child('job.json')->slurp );
    my $remote = File::Temp->newdir;
    my $repos  = pinned( "$remote", $job->{repos} // {} );
    my $perl   = $Config::Config{prefix};
    my $name   = "clod-replica-run-$$";
    my $podman = sub ( $how, @cmd ) { App::Clod::Deps::run( { merge => 1, timeout => 300, %$how }, @PODMAN, @cmd ) };
    $podman->( {}, qw{run --detach --systemd=always}, @$run, '--name', $name, '--volume', "$perl:$perl:ro", '--volume', "$fixture:/fixture:ro", '--volume', "$remote:/remote:ro", $IMAGE );
    my $result = eval {
        $podman->( {}, 'exec', $name, @RUNNING );
        $podman->( {}, 'exec', $name, qw{sh -ec}, $SETUP );
        $podman->( {}, 'exec', $name, qw{systemctl start clod-fake-github} );
        my $got = $body->( $name, $podman, $job );
        $got->{repos} = $repos;
        $got;
    };
    my $error = $@;
    return { %$result, container => $name }         if $keep && $result;
    warn "could not remove the container $name: $@" if !eval { $podman->( { timeout => $TIMEOUT }, 'rm', '--force', $name ); 1 };
    die $error                                      if !$result;
    return $result;
}

# Starts the worker in the container $name, waits $timeout seconds at most for
# the jobs of the fixture as $WAIT does, and returns jobs and calls, as run
# returns them.
sub jobs_of ( $name, $podman, $timeout ) {
    $podman->( {}, 'exec', $name, qw{systemctl start clod-worker} );
    my $out   = $podman->( { timeout => $timeout + 300 }, 'exec', $name, @AS_WORKER, qw{/opt/replica/perl/bin/perl -Ilib script/clod eval}, $WAIT =~ s{JOB_TIMEOUT}{$timeout}gr );
    my $last  = ( split m{\n}, $out )[-1]                                                         // q{};
    my $calls = eval { $podman->( {}, 'exec', $name, qw{cat /opt/replica/fixture/calls.jsonl} ) } // q{};
    return { jobs => Mojo::JSON::decode_json($last), calls => Mojo::JSON::decode_json( '[' . join( q{,}, split m{\n}, $calls ) . ']' ) };
}

=func unschedule_all

C<($minion)>.  Removes each schedule of L<App::Clod::Tasks/schedule> from
C<$minion>, so that no sweep queues a job while a replica waits for the jobs
of a fixture.  Each load of the app makes them again, so the wait of L</run>
calls this after its own load.

Returns nothing.

    App::Clod::Replica::unschedule_all( app->minion );

=cut

sub unschedule_all ($minion) {
    for my $name ( sort keys %App::Clod::Tasks::SCHEDULES ) { $minion->unschedule($name) }
    return;
}

=func replays

C<($checkout)>.  The fixtures in F<t/data/replays> of the git checkout
C<$checkout>, default L<App::Clod/checkout>.  Each fixture is a job of the bot
that failed, for L</replay>.

Returns a L<Mojo::Collection> of L<Mojo::File>, the directories, by name.  It
is empty when there is no such directory.  Dies when there is no checkout.

    say for App::Clod::Replica::replays()->each;

=cut

sub replays ( $checkout = App::Clod::checkout() ) {
    die "There is no checkout to find the replays in\n" if !defined $checkout;
    my $dir = Mojo::File->new( "$checkout", qw{t data replays} );
    return Mojo::Collection->new if !-d $dir;
    return $dir->list( { dir => 1 } )->grep( sub { -d $_ } );
}

=func replay

C<($fixture)>.  Runs the job of the fixture C<$fixture> as L</run> does, and
compares the last job with F<expect.json> of the fixture, as C<like> of
L<Test2::V0> compares.  So each key of F<expect.json> must be in the job, with
the same value, and the job can have more keys.

Returns the hash of L</run>, with C<differences>: Str, a table of each value
that does not match, or undef when the job matches.  Dies as L</run> dies, and
when F<expect.json> cannot be read.

    my $replay = App::Clod::Replica::replay('t/data/replays/harness_fix');
    print $replay->{differences} // "ok\n";

=cut

sub replay ($fixture) {
    my $expect = Mojo::JSON::decode_json( Mojo::File->new( $fixture, 'expect.json' )->slurp );
    my $replay = run($fixture);
    my $delta  = Test2::Compare::compare( $replay->{jobs}[-1], $expect, \&Test2::Compare::relaxed_convert );
    return { %$replay, differences => $delta ? $delta->diag->as_string : undef };
}

=func pinned

C<($remote, \%repos)>.  Clones each repository of C<%repos> from its host,
bare, into F<$remote/Owner/Name.git>, and points C<main>, which the fake
GitHub names as the default branch, and C<HEAD> at one commit of it.  Each
key of C<%repos> is C<Owner/Name>, and each value a hash: C<url>, what to
clone; and C<commit>, the commit to pin, or C<before>, a time that
C<git rev-list --before> takes, for the last commit of the default branch
before it.

Returns HashRef[Str]: the commit of each repository.  Dies when a
repository has no commit before C<before>, or names neither key, and as
L<App::Clod::Deps/run> dies when git fails.

    my $commits = App::Clod::Replica::pinned( $remote, { 'Owner/Name' => { url => $url, before => '2026-12-17T22:57:28Z' } } );

=cut

sub pinned ( $remote, $repos ) {
    my %commit;
    for my $repo ( sort keys %$repos ) {
        my %want = %{ $repos->{$repo} };
        my $bare = "$remote/$repo.git";
        App::Clod::Deps::run( { merge => 1, timeout => $TIMEOUT }, qw{git clone --quiet --bare}, $want{url}, $bare );
        my $git = sub (@args) { App::Clod::Deps::run( {}, qw{git -C}, $bare, @args ) };
        my $sha = $want{commit} // $git->( qw{rev-list -1}, '--before=' . ( $want{before} // die "$repo names no commit and no time\n" ), 'HEAD' );
        chomp $sha;
        die "$repo has no commit before $want{before}\n" if $sha eq q{};
        $git->( qw{update-ref refs/heads/main}, $sha );
        $git->(qw{symbolic-ref HEAD refs/heads/main});
        $commit{$repo} = $sha;
    }
    return \%commit;
}

=func fixture

C<($minion, $config, $id)>.  The files of a fixture of the job C<$id>, for
L</run>, so that the replica runs the job as a retry of it starts.
F<job.json> has:

=over

=item C<task> and C<args>

Those of the job.

=item C<options>

C<notes>, the notes of the job but C<@RUN_NOTES>.

=item C<config>

The keys C<@FIXTURE_KEYS> of C<$config>.  C<harness> loses C<standards> when
it is the clone of C<plugin_repo> from C<github_web>, so that the replica
clones it from the fake.

=item C<repos>

For L</pinned>: the repository of the job, from its notes or its first
argument, each of C<tool_spokes>, and C<plugin_repo> when C<harness> lost
C<standards>.  Each is the clone from C<github_web>, at the last commit
before the job was created.

=item C<original>

The C<id>, C<state> and C<result> of the job.

=back

F<claude.json> has one run of F<t/bin/fake-claude> for each transcript of
the last attempt, as L<App::Clod::Evidence/runs> gives them: C<stream>, its
events, and C<commit> when a call of Bash in it ran C<git commit>.  The fake
makes no other change of the run, so a run that changed files needs them
added by hand.  F<github.json> is an empty state.

Returns HashRef[Str]: the name of each file, and its bytes.  Dies when there
is no job C<$id>.

    my $files = App::Clod::Replica::fixture( app->minion, app->clod_config, 86313 );

=cut

sub fixture ( $minion, $config, $id ) {
    my $job   = $minion->job($id) // die "There is no job $id\n";
    my $info  = $job->info;
    my %notes = %{ $info->{notes} // {} };
    delete @notes{@RUN_NOTES};
    my %keep      = map { $_ => $config->{$_} } grep { defined $config->{$_} } @FIXTURE_KEYS;
    my %harness   = %{ $config->{harness}                  // {} };
    my $own_clone = ( ( $harness{standards} // {} )->{git} // q{} ) eq "$config->{github_web}/" . ( $harness{plugin_repo} // q{} ) . '.git';
    delete $harness{standards} if $own_clone;
    $keep{harness} = \%harness if %harness;
    my $arg    = ( grep { ref $_ eq 'HASH' } @{ $info->{args} } )[0] // {};
    my $before = Mojo::Date->new( $info->{created} )->to_datetime;
    my @named  = ( $notes{repo}, $arg->{repo}, ( $arg->{item} // {} )->{repo}, @{ $config->{tool_spokes} // [] }, $own_clone ? $harness{plugin_repo} : () );
    my @repos  = List::Util::uniq( grep { defined } @named );
    my %job    = (
        task     => $info->{task},
        args     => $info->{args},
        options  => { notes => \%notes },
        config   => \%keep,
        repos    => { map { $_ => { url => "$config->{github_web}/$_.git", before => $before } } @repos },
        original => { map { $_ => $info->{$_} } qw{id state result} },
    );
    my $runs = App::Clod::Evidence->new( root => $config->{evidence}, job => $id, attempt => $info->{retries} )->runs;
    return {
        'job.json'    => Mojo::Util::encode( 'UTF-8', $JSON->encode( \%job ) ),
        'claude.json' => $JSON->encode( [ map { scripted_run($_) } @$runs ] ),
        'github.json' => "{}\n",
    };
}

=func scripted_run

C<(\@transcript)>.  One run of F<t/bin/fake-claude> for one transcript of
L<App::Clod::Evidence/runs>, as L</fixture> describes it.

Returns HashRef: C<stream>, and C<commit> when the run committed.

    my $run = App::Clod::Replica::scripted_run($transcript);

=cut

sub scripted_run ($transcript) {
    my ( undef, @lines ) = @$transcript;
    my @stream = map { $_->{event} } @lines;
    my %run    = ( stream => \@stream );
    for my $event (@stream) {
        my $content = ( $event->{message} // {} )->{content};
        next if ref $content ne 'ARRAY';
        for my $part ( grep { ref $_ eq 'HASH' && ( $_->{type} // q{} ) eq 'tool_use' && ( $_->{name} // q{} ) eq 'Bash' } @$content ) {
            $run{commit} = 1 if index( ( $part->{input} // {} )->{command} // q{}, 'git commit' ) >= 0;
        }
    }
    return \%run;
}

1;

=head1 SYNOPSIS

    use App::Clod::Replica ();

    App::Clod::Replica::build('/path/to/App-Clod');

=head1 DESCRIPTION

A replica is a container that is one host of the bot: the two accounts of
the clod recipe of trog-provisioner, its workspace, its sudoers file and its
worker unit, each with the same modes, groups and umask.  The image holds no
token, and only a container of L</evaluate> gets one, from its caller.  So the
worker of a replica can run a job of a checkout that the agent
changed, and a fault of the modes or the accounts shows there as it does on
the host.

Rootless podman builds and runs it, as any account that has subordinate ids
in F</etc/subuid> and F</etc/subgid>, and lingering, so that the agent can
rebuild the image from its own clone.  F<metamerge.yml> names the packages.

Each file of F<share/replica> says what of the recipe it mirrors.  A change to
the recipe needs the same change there.

=cut
