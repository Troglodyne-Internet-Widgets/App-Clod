#!perl
use 5.040;
no autovivification;
use warnings FATAL => 'all';
use re '/aasx';
use Test2::V0;
use Test2::Plugin::NoWarnings;
use FindBin::libs;
use File::Temp  ();
use Minion      ();
use Mojo::JSON  ();
use Time::HiRes qw{time};

use App::Clod::Jobs();

my $tmp    = File::Temp->newdir;
my $minion = Minion->new( SQLite => "sqlite:$tmp/minion.db" );
for my $task (qw{fix scan}) {
    $minion->add_task( $task => sub ( $job, $result ) { $result->{fail} ? $job->fail($result) : $job->finish($result) } );
}
my $db = $minion->backend->sqlite->db;

# Jobs of two tasks, finished, failed, waiting, expired, and a child, with finish times an hour apart.
my $HOUR = 3600;
my $now  = int time;
my @done;
for my $pr ( 1 .. 12 ) {
    push @done, $minion->enqueue( fix => [ { pr => $pr } ], { notes => { repo => "Test-Org/r$pr" } } );
}
$minion->enqueue( scan => [ { fail => 1, error => 'bogus' } ] );
$minion->enqueue( scan => [ {} ], { parents => [ $done[0] ] } );
$minion->perform_jobs;
for my $i ( 0 .. $#done ) {
    $db->query( q{update minion_jobs set finished = datetime(?, 'unixepoch') where id = ?}, $now - $HOUR * ( $i + 1 ), $done[$i] );
}
my $waiting = $minion->enqueue( fix => [ {} ] );
my $expired = $minion->enqueue( fix => [ {} ], { expire => 60 } );
$db->query( q{update minion_jobs set expires = datetime('now', '-1 minute') where id = ?}, $expired );

# What Minion lists for the options, without the children and the time of the query.
sub minion_list ($options) {
    my ( $it, @all ) = ( $minion->jobs($options) );
    while ( my $info = $it->next ) {
        delete @$info{qw{children time}};
        push @all, $info;
    }
    return \@all;
}

subtest list => sub {
    for my $options ( {}, { tasks => ['fix'] }, { states => ['failed'] }, { tasks => [qw{fix scan}], states => [qw{finished inactive}] }, { tasks => [] } ) {
        my $label = Mojo::JSON::encode_json($options);
        is( App::Clod::Jobs::list( $minion, $options ), minion_list($options), "it lists what Minion lists for $label, newest first" );
    }
    ok( !grep( { $_->{id} == $expired } @{ App::Clod::Jobs::list($minion) } ), 'but not a waiting job that expired, as Minion leaves it out' );
    ok( grep( { $_->{id} == $waiting } @{ App::Clod::Jobs::list($minion) } ),  'and a waiting job that has not' );
    is( App::Clod::Jobs::list( $minion, { tasks => ['scan'] } )->[0]{parents}, [ $done[0] ], 'it decodes the parents of a job' );
    ok( !exists App::Clod::Jobs::list($minion)->[0]{children}, 'and gives no children' );

    my $recent = App::Clod::Jobs::list( $minion, { tasks => ['fix'], states => ['finished'], finished_after => $now - 3 * $HOUR } );
    is( [ map { $_->{id} } @$recent ],                                                                                        [ reverse @done[ 0 .. 2 ] ], 'finished_after keeps the jobs that finished at or after it' );
    is( [ map { $_->{id} } @{ App::Clod::Jobs::list( $minion, { tasks => ['fix'], states => ['finished'], limit => 2 } ) } ], [ reverse @done[ 10, 11 ] ], 'limit keeps the newest' );
};

subtest count => sub {
    for my $options ( {}, { tasks => ['fix'] }, { states => [qw{inactive}] }, { tasks => ['scan'], states => ['failed'] } ) {
        my $label = Mojo::JSON::encode_json($options);
        is( App::Clod::Jobs::count( $minion, $options ), $minion->jobs( {%$options} )->total, "it counts what Minion counts for $label" );
    }
    is( App::Clod::Jobs::count( $minion, { tasks => ['fix'], finished_after => $now - 2 * $HOUR } ), 2, 'and takes finished_after' );
};

done_testing;
