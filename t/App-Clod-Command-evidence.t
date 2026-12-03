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
use Mojo::Util    ();

use App::Clod();
use App::Clod::Evidence();

my $tmp  = File::Temp->newdir;
my $conf = Mojo::File->new( "$tmp", 'clod.conf' );
$conf->spew( Mojo::Util::dumper( { bot => 'test-bot', workspace => "$tmp/ws", evidence => "$tmp/evidence", spokes => ['Test-Org/one'], auth => { trusted_header => 'X-Test-User' } } ) );
my $app = do {
    local $ENV{CLOD_CONFIG} = "$conf";
    App::Clod->new;
};
$app->log->level('fatal');

my $record = App::Clod::Evidence->new( root => "$tmp/evidence", job => 7, attempt => 1 )->recorder( task => 'spoke_fix', dir => '/bogus/work/7', prompt => 'Build a guest.' );
$record->( { type => 'system',    subtype  => 'init' } );
$record->( { type => 'assistant', message  => { content => [ { type => 'text', text => 'Running the preflight.' }, { type => 'tool_use', name => 'Bash', input => { command => 'bin/preflight' } } ] } } );
$record->( { type => 'user',      message  => { content => [ { type => 'tool_result', is_error => 1, content => [ { type => 'text', text => 'x' x 2500 } ] } ] } } );
$record->( { type => 'result',    is_error => 0, result => 'Blocked.', permission_denials => [ { tool_name => 'Bash', tool_input => { command => 'ssh hv' } } ] } );

subtest 'clod evidence' => sub {
    my $out   = capture_stdout { $app->commands->run(qw{evidence 7}) };
    my @lines = split m{\n}, $out;
    is( $lines[0],                '== job 7, attempt 1, run 1',                                             'each run of each attempt has a heading' );
    is( [ @lines[ 1, 2, 3, 4 ] ], [ 'task: spoke_fix', 'dir: /bogus/work/7', 'prompt:', 'Build a guest.' ], 'then what the run was given' );
    like( $lines[5],                                      qr/\A\[\s*\d+[.]\ds\]\ system\ init\z/,               'then each event, after the seconds since the run started' );
    like( $lines[6],                                      qr/says:\ Running\ the\ preflight[.]\z/,              'the text of the model' );
    like( $lines[7],                                      qr/calls\ Bash:\ \{"command":"bin\\\/preflight"\}\z/, 'each call with its input' );
    like( $lines[8],                                      qr/result\ \(error\):\ x{2000}\ \[cut\]\z/,           'each result, cut short, marked when it is an error' );
    like( $lines[9],                                      qr/result:\ Blocked[.]\z/,                            'the result of the run' );
    like( $lines[10],                                     qr/refused:\ .*ssh\ hv/,                              'and each call that claude refused' );
    like( dies { $app->commands->run(qw{evidence 8}) },   qr/job\ 8\ kept\ no\ evidence/,                       'a job that kept nothing says so' );
    like( dies { $app->commands->run(qw{evidence two}) }, qr/Usage:/,                                           'and an argument that is no job id gets the usage' );
};

subtest 'a transcript with text that is not ASCII' => sub {
    my $em_dash     = "\N{EM DASH}";
    my $e_acute     = "\N{LATIN SMALL LETTER E WITH ACUTE}";
    my $record_nine = App::Clod::Evidence->new( root => "$tmp/evidence", job => 9, attempt => 1 )->recorder( task => 'spoke_fix', dir => '/bogus/work/9', prompt => "Build a guest $em_dash now." );
    $record_nine->( { type => 'assistant', message => { content => [ { type => 'text',        text    => "Done $em_dash $e_acute." } ] } } );
    $record_nine->( { type => 'user',      message => { content => [ { type => 'tool_result', content => [ { type => 'text', text => 'x' . $e_acute x 2500 } ] } ] } } );
    $record_nine->( { type => 'assistant', message => { content => [ { type => 'tool_use',    name    => 'Bash', input => { command => "echo $em_dash" } } ] } } );
    $record_nine->( { type => 'result',    result  => 'Done.', permission_denials => [ { tool_name => 'Bash', tool_input => { command => "rm $em_dash" } } ] } );

    my $out   = capture_stdout { $app->commands->run(qw{evidence 9}) };
    my @lines = split m{\n}, $out;
    is( $lines[4], Mojo::Util::encode( 'UTF-8', "Build a guest $em_dash now." ), 'the prompt prints as the UTF-8 that the run was given' );
    like( $lines[5], qr/says:\ Done\ \xE2\x80\x94\ \xC3\xA9[.]\z/, 'and so does the text of the model' );

    my $two_bytes = Mojo::Util::encode( 'UTF-8', $e_acute );
    like( $lines[6], qr/result:\ x(?:\Q$two_bytes\E){999}\ \[cut\]\z/,       'a result is cut before the character that the cut would split' );
    like( $lines[7], qr/calls\ Bash:\ \{"command":"echo\ \xE2\x80\x94"\}\z/, 'the input of a call keeps its UTF-8' );
    like( $lines[9], qr/refused:\ .*"rm\ \xE2\x80\x94"/,                     'and so does a call that claude refused' );
};

done_testing;
