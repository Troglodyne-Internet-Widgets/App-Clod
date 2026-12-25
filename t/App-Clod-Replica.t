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

use App::Clod::Deps ();
use App::Clod::Replica();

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
    is( $names->sort->to_array, [qw{Containerfile clod-worker.service clod.conf clod.sudoers}], 'beside each file of share/replica' );

    like( dies { App::Clod::Replica::build(undef) }, qr{\AThere\ is\ no\ checkout\ to\ build\ the\ replica\ from\n\z}, 'it dies with no checkout' );
    $podman->spew("#!/bin/sh\necho no space >&2\nexit 1\n");
    like( dies { App::Clod::Replica::build($checkout) }, qr{podman\ build\ .*:\ no\ space}, 'and with what podman said when it fails' );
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
        $exec->(
            qw{systemd-run --pipe --wait --quiet -p User=clod -p UMask=0007 -p WorkingDirectory=/opt/replica/App-Clod},
            map( { ( '-E', $_ ) } qw{CLOD_CONFIG=/opt/replica/clod.conf HOME=/opt/replica PERL5LIB=/opt/replica/perl5/lib/perl5 PATH=/opt/replica/perl5/bin:/opt/replica/perl/bin:/usr/bin:/bin} ),
            @cmd
        );
    };

    # In an eval, so that the container goes whatever an assertion dies of.
    my $ok = eval {
        is( $exec->(qw{systemctl is-system-running --wait}), 'running', 'systemd runs, with no unit that failed' );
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

done_testing;
