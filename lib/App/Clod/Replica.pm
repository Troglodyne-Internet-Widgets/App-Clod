package App::Clod::Replica;

# ABSTRACT: Build the image of a host of the bot, to run a job of a checkout in a container

use 5.040;
no autovivification;
use warnings FATAL => 'all';
use re '/aasx';

use Config     ();
use File::Temp ();
use Mojo::File ();
use Mojo::JSON ();

use App::Clod        ();
use App::Clod::Deps  ();
use App::Clod::Spoke ();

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

# As the worker: queue the job of the fixture, wait until no job is left to
# run, and print each job as JSON, on the last line.  JOB_TIMEOUT is replaced
# with $JOB_TIMEOUT, because clod eval keeps its own arguments in @ARGV.
my $WAIT = <<'EOF';
my $job = Mojo::JSON::decode_json( Mojo::File->new(q{/opt/replica/fixture/job.json})->slurp );
my $minion = app->minion;
$minion->enqueue( $job->{task}, $job->{args} // [], $job->{options} // {} );
my $deadline = time + JOB_TIMEOUT;
while ( $minion->stats->{active_jobs} + $minion->stats->{inactive_jobs} ) {
    die "The jobs did not finish in JOB_TIMEOUT seconds\n" if time > $deadline;
    sleep 1;
}
my $jobs = $minion->jobs;
my @all;
while ( my $info = $jobs->next ) { unshift @all, $info }
say Mojo::JSON::encode_json( \@all );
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
container.  The fixture holds:

=over

=item F<job.json>

C<task>, C<args> and C<options>, as L<Minion/enqueue> takes them, and
C<config>, the keys of F<clod.conf> to replace, such as C<spokes>.

=item F<github.json>

The state of L<Test::Clod::FakeGitHub>, which answers at the C<github_api>
of the replica.

=item F<claude.json>

The runs of F<t/bin/fake-claude>, one for each run of claude, in order, as
its C<FAKE_CLAUDE_SCRIPT> says.

=item F<remote>

The bare repositories that the C<github_web> of the replica names, as
F<Owner/Name.git>.

=back

The container has no network but its own loopback, so the job reaches no
host but the fakes.  Returns a hash: C<jobs>, the info of each job, the
first first, as L<Minion::Job/info> gives it; and C<calls>, each call to the
fake GitHub that changed something, as C<[ $what, $path, $json ]>.  Dies as
L<App::Clod::Deps/run> dies when podman fails, and when the jobs do not
finish in C<$JOB_TIMEOUT> seconds.

    my $replay = App::Clod::Replica::run('t/data/jobs/harness_fix');
    say $_->{state} for @{ $replay->{jobs} };

=cut

sub run ($fixture) {
    $fixture = Mojo::File->new($fixture)->to_abs;
    die "There is no job in $fixture\n" if !-e "$fixture/job.json";
    my $perl   = $Config::Config{prefix};
    my $name   = "clod-replica-run-$$";
    my $podman = sub ( $timeout, @cmd ) { App::Clod::Deps::run( { merge => 1, timeout => $timeout }, @PODMAN, @cmd ) };
    $podman->( 300, qw{run --detach --systemd=always --network none --name}, $name, '--volume', "$perl:$perl:ro", '--volume', "$fixture:/fixture:ro", $IMAGE );
    my $result = eval {
        $podman->( 300, 'exec', $name, @RUNNING );
        $podman->( 300, 'exec', $name, qw{sh -ec}, $SETUP );
        $podman->( 300, 'exec', $name, qw{systemctl start clod-fake-github clod-worker} );
        my $out   = $podman->( $JOB_TIMEOUT + 300, 'exec', $name, @AS_WORKER, qw{/opt/replica/perl/bin/perl -Ilib script/clod eval}, $WAIT =~ s{JOB_TIMEOUT}{$JOB_TIMEOUT}gr );
        my $last  = ( split m{\n}, $out )[-1]                                                          // q{};
        my $calls = eval { $podman->( 300, 'exec', $name, qw{cat /opt/replica/fixture/calls.jsonl} ) } // q{};
        { jobs => Mojo::JSON::decode_json($last), calls => Mojo::JSON::decode_json( '[' . join( q{,}, split m{\n}, $calls ) . ']' ) };
    };
    my $error = $@;
    $podman->( 300, 'rm', '--force', $name );
    die $error if !$result;
    return $result;
}

1;

=head1 SYNOPSIS

    use App::Clod::Replica ();

    App::Clod::Replica::build('/path/to/App-Clod');

=head1 DESCRIPTION

A replica is a container that is one host of the bot: the two accounts of
the clod recipe of trog-provisioner, its workspace, its sudoers file and its
worker unit, each with the same modes, groups and umask.  It holds no token.
So the worker of a replica can run a job of a checkout that the agent
changed, and a fault of the modes or the accounts shows there as it does on
the host.

Rootless podman builds and runs it, as any account that has subordinate ids
in F</etc/subuid> and F</etc/subgid>, and lingering, so that the agent can
rebuild the image from its own clone.  F<metamerge.yml> names the packages.

Each file of F<share/replica> says what of the recipe it mirrors.  A change to
the recipe needs the same change there.

=cut
