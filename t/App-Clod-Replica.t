#!perl
use 5.040;
no autovivification;
use warnings FATAL => 'all';
use re '/aasx';
use Test2::V0;
use Test2::Plugin::NoWarnings;
use FindBin::libs;
use Config           ();
use FindBin          ();
use File::Temp       ();
use Mojo::File       ();
use Mojo::JSON       ();
use Minion           ();
use Mojo::Util       ();
use Test::MockModule ();

use App::Clod::Deps     ();
use App::Clod::Evidence ();
use App::Clod::Tasks    ();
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
    is( $names->sort->to_array, [qw{Containerfile clod-claude.sh clod-fake-github.service clod-worker.service clod.conf clod.sudoers fake-claude}], 'beside each file of share/replica' );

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
        { jobs => [ { task => 'spoke_fix', state => 'finished' } ], calls => [ [ 'pull', '/repos/O/N/pulls', { title => 't' } ] ], repos => {} },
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

subtest 'evaluate' => sub {
    my $fixture = Mojo::File->new( "$tmp", 'eval-fixture' )->make_path;
    $fixture->child('job.json')->spew('{"task":"spoke_fix","args":[{}]}');
    my $out = Mojo::File->new( "$tmp", 'eval-out' );
    like( dies { App::Clod::Replica::evaluate( "$fixture", "$out", {} ) }, qr{\AThere\ is\ no\ Claude\ token\n\z}, 'it dies with no token' );

    # A podman that records each command and what it read, and answers as run's does.
    my $log     = Mojo::File->new( "$tmp", 'podman-eval.log' );
    my $stdin   = Mojo::File->new( "$tmp", 'podman-eval.stdin' );
    my $podman  = Mojo::File->new( "$tmp", 'podman-eval' );
    my $program = Mojo::File->new( "$tmp", 'claude' )->spew("#!/bin/sh\n")->chmod( oct '0755' );
    $podman->spew(<<~"EOF")->chmod( oct '0755' );
        #!/bin/sh
        printf '%s\\n' "\$*" >> '$log'
        case "\$*" in
          *"exec -i"*) cat >> '$stdin' ;;
          *"cat /tmp/marketplaces"*) echo Owner/market ;;
          *"cat /tmp/plugins"*) echo one\@market ;;
          *"claude --version"*) echo '9.9 (Claude Code)' ;;
          *"clod eval"*) echo '[{"task":"spoke_fix","state":"finished"}]' ;;
          "cp "*) for last; do :; done; mkdir -p "\$last"; touch "\$last/copied" ;;
          "rm "*) if [ -e '$tmp/rm-fails' ]; then echo still stopping >&2; exit 1; fi ;;
        esac
        EOF
    local @App::Clod::Replica::PODMAN = ("$podman");

    my $result = App::Clod::Replica::evaluate( "$fixture", "$out", { token => 'the token', programs => ["$program"], model => 'test-model' } );
    is( $result, { jobs => [ { task => 'spoke_fix', state => 'finished' } ], calls => [], repos => {}, claude => '9.9 (Claude Code)' }, 'it returns the jobs, the calls, the repos and the version of claude' );
    is( Mojo::JSON::decode_json( $out->child('result.json')->slurp ), $result, 'and writes the same into result.json of the out directory' );
    ok( -e $out->child( 'remote', 'copied' ) && -e $out->child( 'evidence', 'copied' ), 'beside the remote and the evidence that it copied out of the container' );
    is( $stdin->slurp, 'the token', 'the token reaches the container on the standard input' );
    my $seen = $log->slurp;
    unlike( $seen, qr{the\ token}, 'and on no argument list' );
    my ($start) = grep { m{\Arun\ } } split m{\n}, $seen;
    unlike( $start, qr{--network}, 'the container has the network, for the API of claude' );
    like( $start, qr{--volume\ \Q$program\E:/usr/local/bin/claude:ro}, 'and each program, read-only, on the PATH' );
    like( $seen,  qr{REPLICA_MODEL=test-model},                        'the setup of the agent gets the model' );
    like( $seen,  qr{REPLICA_PERLBREW=\ },                             'and no perlbrew root, with no perl' );
    unlike( $seen, qr{floor-perls}, 'and no perl goes into the container' );
    my $add     = index $seen, 'claude plugin marketplace add Owner/market';
    my $install = index $seen, 'claude plugin install one@market';
    ok( $add >= 0 && $install > $add, 'and claude adds each marketplace that the settings declare, then installs each plugin that they enable' );
    like( $seen,                      qr{setpriv\ [^\n]*claude\ plugin\ install}, 'as the agent' );
    like( ( split m{\n}, $seen )[-1], qr{\Arm\ --force\ clod-replica-run-},       'and it removes the container at the end' );

    like( dies { App::Clod::Replica::evaluate( "$fixture", "$out", { token => 'the token' } ) }, qr{is\ not\ empty}, 'it dies when the out directory is not empty' );

    Mojo::File->new( "$tmp", 'rm-fails' )->touch;
    my $stuck;
    my $why    = qr{still\ stopping};
    my $cannot = qr{could\ not\ remove\ the\ container};
    like( warning { $stuck = App::Clod::Replica::evaluate( "$fixture", "$out-stuck", { token => 'the token' } ) }, qr{$cannot\ clod-replica-run-\d+:\ .*$why}s, 'a container that podman cannot remove is a warning' );
    is( Mojo::JSON::decode_json( Mojo::File->new("$out-stuck/result.json")->slurp ), $stuck, 'and the result of the jobs is still returned and written' );
    Mojo::File->new( "$tmp", 'rm-fails' )->remove;

    $log->remove;
    my $kept = App::Clod::Replica::evaluate( "$fixture", "$out-kept", { token => 'the token', keep => 1 } );
    like( $kept->{container}, qr{\Aclod-replica-run-}, 'with keep, it names the container' );
    unlike( $log->slurp, qr{^rm\ }m, 'and leaves it running' );

    # Perls of perlbrew, which say where they were built, as the prefix of a perl does.
    my $brew = Mojo::File->new( "$tmp", 'brew' );
    my @floor;
    for my $at ( "$brew/perls/perl-5.40.9", "$brew/perls/perl-5.38.9", "$tmp/other/perls/perl-5.36.9", "$tmp/loose/perl-5.34.9" ) {
        my $perl = Mojo::File->new( $at, 'bin' )->make_path->child('perl');
        $perl->spew("#!/bin/sh\nprintf %s '$at'\n")->chmod( oct '0755' );
        push @floor, $at;
    }
    $log->remove;
    App::Clod::Replica::evaluate( "$fixture", "$out-perls", { token => 'the token', perls => [ @floor[ 0, 1 ] ] } );
    my $with  = $log->slurp;
    my ($run) = grep { m{\Arun\ } } split m{\n}, $with;
    ok( index( $run, "--volume $floor[0]:/opt/replica/floor-perls/perl-5.40.9:ro" ) >= 0, 'each perl goes, read-only, into the container' );
    like( $with, qr{^\ sh\ \Q$brew\E\ perl-5[.]40[.]9\ perl-5[.]38[.]9$}m, 'and the worker gets a copy of each, in the root where they were built' );
    like( $with, qr{REPLICA_PERLBREW=\Q$brew\E\ },                         'which is the perlbrew root of clod.conf' );
    is( dies { App::Clod::Replica::evaluate( "$fixture", "$out-two", { token => 'the token', perls => [ @floor[ 0, 2 ] ] } ) }, "$floor[2] is in the perlbrew root $tmp/other, and another perl is in $brew\n", 'it dies for perls of two roots' );
    like( dies { App::Clod::Replica::evaluate( "$fixture", "$out-loose", { token => 'the token', perls => [ $floor[3] ] } ) }, qr{is\ not\ a\ perl\ of\ perlbrew}, 'and for a perl that is not in a perls directory' );
};

subtest 'pinned' => sub {
    my $upstream = Mojo::File->new( "$tmp", 'upstream' );
    Test::Clod::FakeGitHub::seed( "$upstream", 'Test-Org/one', 'README', "one\n" );
    my $seed  = Mojo::File->new( "$tmp", qw{seed Test-Org one} );
    my $first = Test::Clod::FakeGitHub::git( q{-C}, "$seed", qw{rev-parse HEAD} );
    chomp $first;
    $seed->child('README')->spew("two\n");
    App::Clod::Deps::run( { env => { %ENV, GIT_COMMITTER_DATE => '2090-01-01T00:00:00Z' } }, qw{git -C}, "$seed", qw{-c user.name=t -c user.email=t@test.test commit --quiet -am two} );
    Test::Clod::FakeGitHub::git( q{-C}, "$seed", qw{push --quiet}, "$upstream/Test-Org/one.git", 'main' );
    my $url = "file://$upstream/Test-Org/one.git";

    my $remote = File::Temp->newdir;
    my $head   = App::Clod::Replica::pinned( "$remote", { 'Test-Org/one' => { url => $url, before => '2099-01-01T00:00:00Z' } } );
    my $last   = Test::Clod::FakeGitHub::git( q{-C}, "$seed", qw{rev-parse HEAD} );
    chomp $last;
    is( $head, { 'Test-Org/one' => $last }, 'a time after the last commit pins the last commit' );
    my $main = Test::Clod::FakeGitHub::git( q{-C}, "$remote/Test-Org/one.git", qw{rev-parse main} );
    is( $main, "$last\n", 'on main of the bare clone, which the fake GitHub names as the default branch' );

    $remote = File::Temp->newdir;
    is( App::Clod::Replica::pinned( "$remote", { 'Test-Org/one' => { url => $url, before => '2089-01-01T00:00:00Z' } } ), { 'Test-Org/one' => $first }, 'a time between two commits pins the first' );

    $remote = File::Temp->newdir;
    is( App::Clod::Replica::pinned( "$remote", { 'Test-Org/one' => { url => $url, commit => $first } } )->{'Test-Org/one'}, $first,   'a commit pins that commit' );
    is( Test::Clod::FakeGitHub::git( q{-C}, "$remote/Test-Org/one.git", qw{log -1 --format=%s HEAD} ),                      "seed\n", 'and HEAD is that commit' );

    $remote = File::Temp->newdir;
    like( dies { App::Clod::Replica::pinned( "$remote", { 'Test-Org/one' => { url => $url, before => '2001-01-01T00:00:00Z' } } ) }, qr{\ATest-Org/one\ has\ no\ commit\ before\ 2001},    'a time before the first commit dies' );
    like( dies { App::Clod::Replica::pinned( "$remote", { 'Test-Org/two' => { url => $url } } ) },                                   qr{\ATest-Org/two\ names\ no\ commit\ and\ no\ time}, 'and so does a repository with neither' );
};

subtest 'fixture' => sub {
    my $minion = Minion->new( SQLite => "sqlite:$tmp/minion.db" );
    my $id     = $minion->enqueue( harness_fix => [ { repo => 'Test-Org/one', by => 'someone' } ], { notes => { issue => { number => 12 }, minion_pid => 4, progress => { events => 3 } } } );
    my %config = (
        bot              => 'test-bot',
        workspace        => '/bogus/workspace',
        evidence         => "$tmp/evidence",
        github_web       => 'https://test.test',
        auth             => { user => 'admin', password_sha256 => 'f' x 64 },
        secrets          => ['a secret'],
        authorized_users => ['someone'],
        tool_spokes      => ['Test-Org/tool'],
        harness          => { plugin_repo => 'Test-Org/plugin', flavor => 'test-flavor', standards => { git => 'https://test.test/Test-Org/plugin.git', path => 'skills/x' } },
    );
    my $evidence = App::Clod::Evidence->new( root => "$tmp/evidence", job => $id, attempt => 0 );
    my $record   = $evidence->recorder( task => 'harness_fix', dir => '/bogus/work', prompt => 'Fix it.' );
    $record->( { type => 'assistant', message => { content => [ { type => 'text', text => 'caf' . chr 0xE9 }, { type => 'tool_use', name => 'Bash', input => { command => 'git commit -m done' } } ] } } );
    $record->( { type => 'result', is_error => Mojo::JSON::false, result => 'Done.' } );
    $evidence->recorder( task => 'harness_fix', dir => '/bogus/work', prompt => 'Again.' )->( { type => 'result', result => 'No change.' } );

    my $files   = App::Clod::Replica::fixture( $minion, \%config, $id );
    my $job     = Mojo::JSON::decode_json( $files->{'job.json'} );
    my $created = Mojo::Date->new( $minion->job($id)->info->{created} )->to_datetime;
    is( [ @{$job}{qw{task args}} ], [ 'harness_fix', [ { repo => 'Test-Org/one', by => 'someone' } ] ], 'the fixture has the task and the arguments of the job' );
    is( $job->{options}, { notes => { issue => { number => 12 } } }, 'and the notes that a retry resumes from, without those of the run' );
    is( $job->{config},  { authorized_users => ['someone'], tool_spokes => ['Test-Org/tool'], harness => { plugin_repo => 'Test-Org/plugin', flavor => 'test-flavor' } }, 'and of the configuration no secret and no path, and no standards that the replica clones from itself' );
    is(
        $job->{repos},
        { map { $_ => { url => "https://test.test/$_.git", before => $created } } qw{Test-Org/one Test-Org/tool Test-Org/plugin} },
        'it pins the spoke, the tool spokes and the standards at the last commit before the job was created',
    );
    is( $job->{original}, { id => $id, state => 'inactive', result => undef }, 'and says what the job was' );

    my $runs = Mojo::JSON::decode_json( $files->{'claude.json'} );
    is( scalar @$runs,                                    2,                         'claude.json has one run for each transcript' );
    is( $runs->[0]{commit},                               1,                         'a run that ran git commit commits' );
    is( $runs->[0]{stream}[0]{message}{content}[0]{text}, 'caf' . chr 0xE9,          'with the events of the transcript, each character as it was' );
    is( [ map { $_->{stream}[-1]{result} } @$runs ],      [ 'Done.', 'No change.' ], 'in the order that the runs ran' );
    ok( !exists $runs->[1]{commit}, 'and a run that did not commit does not' );
    is( $files->{'github.json'}, "{}\n", 'the fake GitHub starts empty' );

    $config{harness}{standards} = { git => 'https://elsewhere.test/standards.git', path => 'x' };
    $job = Mojo::JSON::decode_json( App::Clod::Replica::fixture( $minion, \%config, $id )->{'job.json'} );
    is( $job->{config}{harness}{standards}, $config{harness}{standards}, 'standards from elsewhere stay' );
    ok( !$job->{repos}{'Test-Org/plugin'}, 'and the plugin is not cloned' );
    like( dies { App::Clod::Replica::fixture( $minion, \%config, $id + 1 ) }, qr{\AThere\ is\ no\ job\ }, 'a job that is not there dies' );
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

# The token of an evaluation, end to end in the image: a claude that is a fake
# for every run, but that the wrapper must give the token that came on stdin.
subtest 'an evaluation in the replica' => sub {
    skip_all 'AUTHOR_TESTING builds the image and evaluates a job in it' if !$ENV{AUTHOR_TESTING};
    App::Clod::Replica::build();
    my $fixture = Mojo::File->new( "$tmp", 'eval-spoke_fix' )->make_path;
    Test::Clod::FakeGitHub::seed( $fixture->child('remote')->to_string, 'Replica-Org/replica', 'CLAUDE.md', "# CLAUDE.md\n\nThe spoke of the replica.\n" );
    $fixture->child('seed')->remove_tree;
    my %item = ( repo => 'Replica-Org/replica', number => 7, kind => 'fix', is_pr => 0, title => 'Fix the thing!', requester => 'trusted' );
    $fixture->child('job.json')->spew( Mojo::JSON::encode_json( { task => 'spoke_fix', args => [ { item => \%item, repo => 'Replica-Org/replica', instructions => 'do it' } ], config => { authorized_users => ['trusted'], owners => ['Replica-Org'] } } ) );
    $fixture->child('github.json')->spew('{}');
    my $answer = { type => 'result', is_error => Mojo::JSON::false, structured_output => { title => 'A title', summary => 'What changed.' }, total_cost_usd => 0.5, usage => {} };
    $fixture->child('claude.json')->spew( Mojo::JSON::encode_json( [ { stream => [$answer], commit => 1 } ] ) );
    my $claude = Mojo::File->new( "$tmp", qw{eval-bin claude} );
    $claude->dirname->make_path;
    $claude->spew(<<~'EOF')->chmod( oct '0755' );
        #!/bin/sh
        [ "$1" = --version ] && { echo '0.0 (fake)'; exit 0; }
        [ "$CLAUDE_CODE_OAUTH_TOKEN" = replica-test-token ] || { echo 'claude got the wrong token' >&2; exit 9; }
        exec /opt/replica/fake-claude "$@"
        EOF

    my $out    = Mojo::File->new( "$tmp", 'eval-spoke_fix-out' );
    my $result = App::Clod::Replica::evaluate( "$fixture", "$out", { token => 'replica-test-token', programs => ["$claude"] } );
    my ($job)  = @{ $result->{jobs} };
    is( [ @{$job}{qw{task state}} ], [qw{spoke_fix finished}], 'the fix finishes with the claude of the wrapper, which got the token' ) or diag Mojo::Util::dumper $result;
    is( $result->{claude},           '0.0 (fake)',             'and says which claude ran' );
    my $branch = $job->{result}{branch} // q{};
    ok( length( Test::Clod::FakeGitHub::git( q{-C}, $out->child(qw{remote Replica-Org replica.git})->to_string, qw{rev-parse --verify}, $branch ) ), 'the branch that the job pushed is in the remote that it copied out' );
    ok( -d $out->child('evidence'),                                                                                                                  'beside the evidence' );
};

subtest unschedule_all => sub {
    my $minion = Minion->new( SQLite => "sqlite:$tmp/unschedule.db" );
    App::Clod::Tasks::schedule($minion);
    ok( $minion->unschedule('inbox'), 'the app makes the schedules' );
    App::Clod::Tasks::schedule($minion);
    App::Clod::Replica::unschedule_all($minion);
    my @left;
    for my $name ( sort keys %App::Clod::Tasks::SCHEDULES ) { push @left, $name if $minion->unschedule($name) }
    is( \@left, [], 'and none of them is left after unschedule_all' );
};

subtest 'replays' => sub {
    my $checkout = Mojo::File->new( "$tmp", 'replays-checkout' )->make_path;
    is( App::Clod::Replica::replays($checkout)->to_array, [], 'a checkout with no t/data/replays has no replay' );
    my $dir = $checkout->child(qw{t data replays})->make_path;
    $dir->child('second')->make_path;
    $dir->child('first')->make_path;
    $dir->child('README')->spew("not a fixture\n");
    is( App::Clod::Replica::replays($checkout)->map('basename')->to_array, [qw{first second}], 'each directory there is a replay, by name, and a file is not' );
    like( dies { App::Clod::Replica::replays(undef) }, qr{\AThere\ is\ no\ checkout\ to\ find\ the\ replays\ in\n\z}, 'it dies with no checkout' );
};

subtest 'replay' => sub {
    my $fixture = Mojo::File->new( "$tmp", 'replay-fixture' )->make_path;
    my $mock    = Test::MockModule->new('App::Clod::Replica')->redefine(
        run => sub ($dir) {
            is( $dir, "$fixture", 'it runs the fixture' );
            return { jobs => [ { task => 'spoke_fix', state => 'finished' }, { task => 'harness_fix', state => 'finished', result => { pr => 101, extra => 1 } } ], calls => [], repos => {} };
        }
    );
    $fixture->child('expect.json')->spew('{"task":"harness_fix","result":{"pr":101}}');
    my $replay = App::Clod::Replica::replay("$fixture");
    is( $replay->{differences}, undef, 'the last job matches when it has each key of expect.json, and more' );
    is( $replay->{calls},       [],    'and it returns what run returned' );
    $fixture->child('expect.json')->spew('{"task":"harness_fix","state":"failed","result":{"pr":101}}');
    like( App::Clod::Replica::replay("$fixture")->{differences}, qr{\{state\} .* finished .* failed}, 'a value that differs is in the table of differences, with the two values' );
    $fixture->child('expect.json')->spew('{"task":"spoke_fix"}');
    ok( defined App::Clod::Replica::replay("$fixture")->{differences}, 'only the last job is compared' );
    $fixture->child('expect.json')->remove;
    like( dies { App::Clod::Replica::replay("$fixture") }, qr{expect\.json}, 'it dies when there is no expect.json' );
};

# Each fixture of t/data/replays, a job of the bot that failed, run again in
# the image.  Its expect.json is what the last job of the replay must match.
subtest 'the replays' => sub {
    skip_all 'AUTHOR_TESTING builds the image and replays each fixture in it' if !$ENV{AUTHOR_TESTING};
    App::Clod::Replica::build();
    my $replays = App::Clod::Replica::replays( Mojo::File->new($FindBin::Bin)->dirname );
    ok( $replays->size, 'there is a fixture to replay' );
    for my $fixture ( $replays->each ) {
        my $replay = App::Clod::Replica::replay("$fixture");
        is( $replay->{differences}, undef, $fixture->basename . ' replays as expect.json says' ) or diag $replay->{differences}, Mojo::Util::dumper( $replay->{jobs} );
    }
};

done_testing;
