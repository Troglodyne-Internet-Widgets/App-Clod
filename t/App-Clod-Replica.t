#!perl
use 5.040;
no autovivification;
use warnings FATAL => 'all';
use re '/aasx';
use Test2::V0;
use Test2::Plugin::NoWarnings;
use FindBin::libs;
use Config     ();
use File::Temp ();
use Mojo::File ();
use Mojo::JSON ();
use Mojo::Util ();

use App::Clod::Deps ();
use App::Clod::Replica();
use Test::Clod::FakeGitHub ();

my $tmp = File::Temp->newdir;

subtest 'build' => sub {
    my $checkout = Mojo::File->new( "$tmp", 'checkout' )->make_path;
    my $git      = sub (@args) { App::Clod::Deps::run( { dir => "$checkout" }, qw{git -c user.name=Test -c user.email=test@test.test}, @args ) };
    $git->(qw{init --quiet --initial-branch=trunk});
    $checkout->child('committed')->spew("in the commit\n");
    $git->(qw{add committed});
    $git->(qw{commit --quiet -m one});
    $git->(qw{switch --quiet -c under-test});
    $checkout->child('committed')->spew("on the branch\n");
    $git->(qw{commit --quiet -am two});
    $checkout->child('uncommitted')->spew("not in a commit\n");

    # A podman that records its arguments and the build context that it was given.
    my $seen   = Mojo::File->new( "$tmp", 'seen' );
    my $podman = Mojo::File->new( "$tmp", 'podman' );
    $podman->spew(<<~"EOF")->chmod( oct '0755' );
        #!/bin/sh
        printf '%s\\n' "\$@" > '$seen/args'
        for last; do :; done
        cp -R "\$last" '$seen/context'
        echo built
        EOF
    $seen->make_path;
    local @App::Clod::Replica::PODMAN = ("$podman");

    is( App::Clod::Replica::build($checkout), "built\n", 'it returns what podman printed' );
    my $context = $seen->child('context');
    my $perl    = $Config::Config{prefix};
    is(
        [ split m{\n}, $seen->child('args')->slurp ],
        [ 'build',     '--volume', "$perl:$perl:ro", '--build-arg', "PERL_PREFIX=$perl", '--tag', 'localhost/clod-replica', match(qr{\A/}) ],
        'it builds the image with the perl that runs it, at the same path, read-only, and names that path to the build',
    );
    is( $context->child( 'App-Clod', 'committed' )->slurp, "on the branch\n", 'the context has a clone of the checkout, on its branch' );
    ok( -d $context->child( 'App-Clod',  '.git' ),        'which is a git checkout, as App::Clod::checkout wants' );
    ok( !-e $context->child( 'App-Clod', 'uncommitted' ), 'and has nothing that the checkout did not commit' );
    my $worktree = Mojo::File->new( "$tmp", 'worktree' );
    $git->( qw{worktree add --quiet -b in-a-worktree}, "$worktree" );
    $worktree->child('committed')->spew("in the worktree\n");
    $git->( q{-C}, "$worktree", qw{commit --quiet -am three} );
    $context->remove_tree;
    App::Clod::Replica::build($worktree);
    is( $context->child( 'App-Clod', 'committed' )->slurp, "in the worktree\n", 'a worktree of a checkout gives a clone on the branch of the worktree' );

    my $names = $context->list->map('basename');
    is( $names->sort->to_array, [qw{Containerfile clod-fake-github.service clod-worker.service clod.conf clod.sudoers fake-claude}], 'beside each file of share/replica' );

    like( dies { App::Clod::Replica::build(undef) }, qr{\AThere\ is\ no\ checkout\ to\ build\ the\ replica\ from\n\z}, 'it dies with no checkout' );
    $podman->spew("#!/bin/sh\necho no space >&2\nexit 1\n");
    like( dies { App::Clod::Replica::build($checkout) }, qr{podman\ build\ .*:\ no\ space}, 'and with what podman said when it fails' );
};

subtest 'run' => sub {
    my $fixture = Mojo::File->new( "$tmp", 'fixture' )->make_path;
    like( dies { App::Clod::Replica::run("$fixture") }, qr{\AThere\ is\ no\ job\ in\ }, 'it dies on a fixture with no job' );
    $fixture->child('job.json')->spew('{"task":"spoke_fix","args":[{}]}');

    # A podman that records each command, and answers the eval of the jobs and the cat of the calls.
    my $log    = Mojo::File->new( "$tmp", 'podman-run.log' );
    my $podman = Mojo::File->new( "$tmp", 'podman-run' );
    $podman->spew(<<~"EOF")->chmod( oct '0755' );
        #!/bin/sh
        echo "\$1 \$3" >> '$log'
        case "\$*" in
          *"clod eval"*) [ -e '$tmp/eval-fails' ] && { echo no worker >&2; exit 1; }; echo warming up; echo '[{"task":"spoke_fix","state":"finished"}]' ;;
          *calls.jsonl*) echo '["pull","/repos/O/N/pulls",{"title":"t"}]' ;;
        esac
        EOF
    local @App::Clod::Replica::PODMAN = ("$podman");

    is(
        App::Clod::Replica::run("$fixture"),
        { jobs => [ { task => 'spoke_fix', state => 'finished' } ], calls => [ [ 'pull', '/repos/O/N/pulls', { title => 't' } ] ] },
        'it returns the jobs from the last line of the eval, and each call that the fake GitHub recorded'
    );
    my @seen = split m{\n}, $log->slurp;
    like( $seen[0],  qr{\Arun\ --systemd=always},     'it starts a container' );
    like( $seen[-1], qr{\Arm\ clod-replica-run-$$\z}, 'and removes it at the end' );

    $log->remove;
    Mojo::File->new( "$tmp", 'eval-fails' )->touch;
    like( dies { App::Clod::Replica::run("$fixture") }, qr{no\ worker}, 'it dies with what podman said when the job cannot run' );
    like( ( split m{\n}, $log->slurp )[-1],             qr{\Arm\ },     'and still removes the container' );
};

# The image itself, built and run with rootless podman.
subtest 'the replica' => sub {
    skip_all 'AUTHOR_TESTING builds and runs the image' if !$ENV{AUTHOR_TESTING};
    my $perl = $Config::Config{prefix};
    App::Clod::Replica::build();
    my $name = "clod-replica-test-$$";
    my $run  = sub (@cmd) { App::Clod::Deps::run( { merge => 1, timeout => 300 }, @App::Clod::Replica::PODMAN, @cmd ) };
    $run->( qw{run --detach --systemd=always --network none --name}, $name, '--volume', "$perl:$perl:ro", $App::Clod::Replica::IMAGE );
    my $exec = sub (@cmd) {
        my $out = eval { $run->( 'exec', $name, @cmd ) } // $@;
        chomp $out;
        $out;
    };

    # A command as the worker unit runs: its account, umask and environment.
    my $as_worker = sub (@cmd) {
        $exec->( @App::Clod::Replica::AS_WORKER, @cmd );
    };

    # In an eval, so that the container goes whatever an assertion dies of.
    my $ok = eval {
        is( $exec->(@App::Clod::Replica::RUNNING), 'running', 'systemd runs, with no unit that failed' );
        $exec->(qw{systemctl start clod-worker});
        is( $exec->(qw{systemctl is-active clod-worker}),                                 'active',                     'the worker unit starts' );
        is( $exec->( qw{stat -c}, '%a %U:%G', '/opt/replica/workspace' ),                 '3770 clod:clod-agent',       'the workspace has the mode and the group of the host' );
        is( $as_worker->( qw{sudo -n -H -u clod-agent sh -c}, 'id -un; umask' ),          "clod-agent\n0007",           'the worker runs as the agent through sudo, with the umask that shares the workspace' );
        is( $as_worker->(qw{sudo -n -H -u clod-agent mkdir /opt/replica/workspace/made}), q{},                          'and the agent can write in the workspace' );
        is( $exec->( qw{stat -c}, '%a %U:%G', '/opt/replica/workspace/made' ),            '2770 clod-agent:clod-agent', 'with the group of the workspace, which the worker can write too' );

        my $env = $as_worker->( qw{/opt/replica/perl/bin/perl -Ilib script/clod eval}, 'my %e = App::Clod::Tasks::prerequisites_env( undef, app->clod_config, app->home->to_string ); print $e{PERL5LIB}' );
        like( $env, qr{:/opt/replica/workspace/harness-lib/lib/perl5\z}, 'the harness commit of the bot gets the harness lib in the workspace, as on the host' ) or diag $env;
        is( $exec->(qw{stat -c %a /opt/replica/workspace/harness-lib}), '2750', 'which the group of the agent cannot write' );
        1;
    };
    my $error = $@;
    $run->( 'rm', '--force', $name );
    die $error if !$ok;
};

# A job end to end in the image, with the fakes: a fix that commits, and so
# pushes a branch and opens a pull request.
subtest 'a job in the replica' => sub {
    skip_all 'AUTHOR_TESTING builds the image and runs a job in it' if !$ENV{AUTHOR_TESTING};
    App::Clod::Replica::build();
    my $fixture = Mojo::File->new( "$tmp", 'spoke_fix' )->make_path;
    Test::Clod::FakeGitHub::seed( $fixture->child('remote')->to_string, 'Replica-Org/replica', 'CLAUDE.md', "# CLAUDE.md\n\nThe spoke of the replica.\n" );
    $fixture->child('seed')->remove_tree;
    my %item = ( repo => 'Replica-Org/replica', number => 7, kind => 'fix', is_pr => 0, title => 'Fix the thing!', requester => 'trusted' );
    $fixture->child('job.json')->spew( Mojo::JSON::encode_json( { task => 'spoke_fix', args => [ { item => \%item, repo => 'Replica-Org/replica', instructions => 'do it' } ], config => { authorized_users => ['trusted'], owners => ['Replica-Org'] } } ) );
    $fixture->child('github.json')->spew('{}');
    my $answer = { type => 'result', is_error => Mojo::JSON::false, structured_output => { title => 'A title', summary => 'What changed.' }, total_cost_usd => 0.5, usage => {} };
    $fixture->child('claude.json')->spew( Mojo::JSON::encode_json( [ { stream => [$answer], commit => 1 } ] ) );

    my $replay = App::Clod::Replica::run("$fixture");
    my ($job) = @{ $replay->{jobs} };
    is( [ @{$job}{qw{task state}} ], [qw{spoke_fix finished}], 'the fix finishes in the replica' ) or diag Mojo::Util::dumper $replay;
    like( $job->{result}, { pr => 101, commits => 1, branch => qr{\Aclod/\d+-fix-the-thing\z} }, 'with the branch, the commit and the pull request' );
    my ($pull) = grep { $_->[0] eq 'pull' } @{ $replay->{calls} };
    is( $pull->[2]{title}, 'A title', 'which it opened on the fake GitHub, with the title from the run of claude' );
};

done_testing;
