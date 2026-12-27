#!perl
use 5.040;
no autovivification;
use warnings FATAL => 'all';
use re '/aasx';
use Test2::V0;
use Test2::Plugin::NoWarnings;
use File::Temp ();
use FindBin    ();
use IPC::Run   ();
use Mojo::File ();
use Mojo::JSON ();

# t/bin/fake-claude, as the replica runs it: its runs from FAKE_CLAUDE_SCRIPT.
my $dir    = File::Temp->newdir;
my $tmp    = Mojo::File->new("$dir");
my $script = $tmp->child('claude.json');
$script->spew( Mojo::JSON::encode_json( [ { stream => [ { type => 'result', n => 1 } ] }, { stream => [ { type => 'result', n => 2 }, { type => 'result', n => 3 } ], exit => 3 } ] ) );
my $fake = "$FindBin::Bin/bin/fake-claude";

sub claude (%env) {
    local @ENV{ keys %env } = values %env;
    IPC::Run::run( [ $^X, $fake, '-p' ], '<', \'a prompt', '>', \my $out, '2>', \my $err );
    return ( $? >> 8, $out, $err );
}

my @first = claude( FAKE_CLAUDE_SCRIPT => "$script" );
is( [ @first[ 0, 1 ] ], [ 0, qq{{"n":1,"type":"result"}\n} ], 'the first run prints the events of the first run of the script' ) or diag $first[2];
my @second = claude( FAKE_CLAUDE_SCRIPT => "$script" );
is( [ @second[ 0, 1 ] ], [ 3, qq{{"n":2,"type":"result"}\n{"n":3,"type":"result"}\n} ], 'the second run takes the second, with its exit' ) or diag $second[2];
my @third = claude( FAKE_CLAUDE_SCRIPT => "$script" );
like( [ @third[ 0, 2 ] ], [ qr{\A[1-9]}, qr{has\ no\ run\ 2} ], 'a run past the end of the script fails, and says so' );

$tmp->child('claude.json.next')->spew(0);
my $other = $tmp->child('other.jsonl');
$other->spew(qq{{"type":"other"}\n});
my @set = claude( FAKE_CLAUDE_SCRIPT => "$script", FAKE_CLAUDE_STREAM => "$other" );
is( $set[1], qq{{"type":"other"}\n}, 'a variable that is set wins over the script' );

done_testing;
