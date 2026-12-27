#!perl
use 5.040;
no autovivification;
use warnings FATAL => 'all';
use re '/aasx';
use Test2::V0;
use Test2::Plugin::NoWarnings;
use FindBin::libs;
use Capture::Tiny qw{capture_stdout};
use File::Temp    ();
use Mojo::File    ();
use Mojo::JSON    ();
use Mojo::Util    ();

use App::Clod();

my $tmp  = File::Temp->newdir;
my $conf = Mojo::File->new( "$tmp", 'clod.conf' );
$conf->spew( Mojo::Util::dumper( { bot => 'test-bot', workspace => "$tmp/ws", evidence => "$tmp/evidence", minion => "sqlite:$tmp/minion.db", spokes => ['Test-Org/one'], auth => { trusted_header => 'X-Test-User' } } ) );
my $app = do {
    local $ENV{CLOD_CONFIG} = "$conf";
    App::Clod->new;
};
$app->log->level('fatal');
my $id = $app->minion->enqueue( spoke_fix => [ { repo => 'Test-Org/one' } ] );

subtest 'clod fixture' => sub {
    my $dir = "$tmp/fixture";
    my $out = capture_stdout { $app->commands->run( 'fixture', $id, $dir ) };
    is( $out,                          "$dir\n",   'it prints the directory of the fixture' );
    is( ( stat $dir )[2] & oct '7777', oct '0700', 'which only the account that ran it can open' );
    my $listed = Mojo::File->new($dir)->list;
    my @files  = $listed->map('basename')->sort->each;
    is( \@files,                                                                       [qw{claude.json github.json job.json}], 'with the files of the fixture' );
    is( [ map { ( stat "$dir/$_" )[2] & oct '7777' } @files ],                         [ ( oct '0600' ) x 3 ],                 'each of which only that account can read' );
    is( Mojo::JSON::decode_json( Mojo::File->new( $dir, 'job.json' )->slurp )->{task}, 'spoke_fix',                            'and which holds the job' );
    like( dies { $app->commands->run( 'fixture', $id,   $dir ) },         qr{/fixture:\ File\ exists}, 'a directory that is there already dies, and keeps what it holds' );
    like( dies { $app->commands->run( 'fixture', 'two', "$tmp/other" ) }, qr{Usage:\ clod\ fixture},   'a job that is not an id dies with the usage' );
    like( dies { $app->commands->run( 'fixture', $id ) }, qr{Usage:\ clod\ fixture}, 'and so does no directory' );
    ok( !-e "$tmp/other", 'and makes no directory' );
};

done_testing;
