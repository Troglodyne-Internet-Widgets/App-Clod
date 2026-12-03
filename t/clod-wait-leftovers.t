#!perl
use 5.040;
no autovivification;
use warnings FATAL => 'all';
use re '/aasx';
use Test2::V0;
use Test2::Plugin::NoWarnings;
use File::Temp  ();
use IPC::Run    ();
use Mojo::File  ();
use Time::HiRes ();

# The program runs as App::Clod::Tasks::wait_leftovers runs it: with the
# seconds to wait and the directories of a job, as the account of the run.
my $t       = Mojo::File->new(__FILE__)->to_abs->dirname;
my $program = $t->sibling(qw{share agent-bin clod-wait-leftovers});
my $tmp     = Mojo::File->new( File::Temp->newdir->dirname )->child("clod-wait-leftovers-$$");
$tmp = $tmp->make_path->realpath;
END { $tmp->remove_tree if $tmp }

# The start of each line that the program prints after it waited.
my $WAITED = qr{\Awaited\ \d+s\ for\ what\ the\ run\ left\ running:\ };

my $job     = $tmp->child('job')->make_path;
my $scratch = $tmp->child('scratch')->make_path;
my $other   = $tmp->child('other-job')->make_path;

# Starts @cmd in $dir with %env added, and returns its pid.
sub start ( $dir, $env, @cmd ) {
    my $pid = fork // die "fork: $!";
    return $pid if $pid;
    chdir "$dir" or die "chdir $dir: $!";
    local @ENV{ keys %$env } = values %$env;
    open STDOUT, '>', '/dev/null' or die "stdout: $!";
    exec @cmd or die "exec: $!";    ## no critic (logicLAB::ProhibitShellDispatch) it starts a process as a run leaves one, and the program has to find a real process
}

# What the program prints for $seconds and the directories of the job, and
# how many seconds it took.
sub wait_for ($seconds) {
    my ( $out, $err ) = ( q{}, q{} );
    my $began = Time::HiRes::time();
    IPC::Run::run( [ $^X, "$program", $seconds, "$job", "$scratch" ], '<', \undef, '>', \$out, '2>', \$err ) or die "the program failed: $err";
    return ( $out, Time::HiRes::time() - $began );
}

# Whether the process $pid is gone, after it is reaped if it is a child.
sub gone ($pid) {
    waitpid $pid, 0;
    return !kill 0, $pid;
}

subtest 'nothing left' => sub {
    my ( $out, $took ) = wait_for(30);
    is( $out, q{}, 'with no process of the job, it prints nothing' );
    ok( $took < 5, 'and returns at once' ) or diag "it took ${took}s";
};

subtest 'a process that ends by itself' => sub {
    my $pid = start( $job, {}, qw{sleep 2} );
    my ( $out, $took ) = wait_for(30);
    like( $out, qr{${WAITED}sleep\ 2\n\z}, 'it waits for a process that works in the directory of the job, and says so' );
    ok( $took >= 1, 'until it ended' ) or diag "it took ${took}s";
    ok( gone($pid), 'and the process ended by itself' );

    $pid = start( $other, { TMPDIR => "$scratch" }, qw{sleep 2} );
    ($out) = wait_for(30);
    like( $out, qr{${WAITED}sleep\ 2\n\z}, 'and for a process elsewhere that keeps its temporary files in the scratch directory' );
    ok( gone($pid), 'which ended by itself too' );
};

subtest 'a process that starts another, and ends' => sub {
    my $mark = $tmp->child('second-done');
    my $pid  = start( $job, {}, '/bin/sh', '-c', "sleep 1; (sleep 2; touch '$mark') & exit 0" );
    my ( $out, $took ) = wait_for(30);
    ok( -e $mark,   'it waits for a child that the process started while it waited, after the process itself ended' ) or diag $out;
    ok( $took >= 2, 'which takes longer than the process' )                                                           or diag "it took ${took}s";
    ok( gone($pid), 'and the process is gone' );
};

subtest 'a process of another job' => sub {
    my $pid = start( $other, {}, qw{sleep 30} );
    my ( $out, $took ) = wait_for(30);
    is( $out, q{}, 'it does not wait for a process of another job' );
    ok( $took < 5,       'and returns at once' ) or diag "it took ${took}s";
    ok( kill( 0, $pid ), 'and leaves it running' );
    kill 'TERM', $pid;
    ok( gone($pid), 'which this test then stops' );
};

subtest 'a process that does not end' => sub {
    my $pid = start( $job, {}, qw{sleep 60} );
    my ($out) = wait_for(1);
    like( $out, qr{\Astopped\ after\ \d+s:\ sleep\ 60\n\z}, 'after the seconds, it stops a process that is still there, and says so' );
    ok( gone($pid), 'and the process is gone' );

    $pid = start( $job, {}, $^X, '-e', '$SIG{TERM} = q{IGNORE}; sleep 60' );
    Time::HiRes::sleep(0.5);
    ($out) = wait_for(1);
    like( $out, qr{\Astopped\ after\ .*\nkilled:\ \S+\ -e\ }, 'and kills a process that ignores the TERM' );
    ok( gone($pid), 'so that it is gone too' );
};

subtest usage => sub {
    my ( $out, $err ) = ( q{}, q{} );
    ok( !IPC::Run::run( [ $^X, "$program", 'soon', "$job" ], '<', \undef, '>', \$out, '2>', \$err ), 'seconds that are not a number fail' );
    like( $err, qr{\Ausage:}, 'with the usage' );
    ok( !IPC::Run::run( [ $^X, "$program", 5 ], '<', \undef, '>', \$out, '2>', \$err ), 'and so does no directory' );
};

done_testing;
