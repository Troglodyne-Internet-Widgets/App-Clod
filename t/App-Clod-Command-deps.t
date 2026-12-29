#!perl
use 5.040;
no autovivification;
use warnings FATAL => 'all';
use re '/aasx';
use Test2::V0;
use Test2::Plugin::NoWarnings;
use FindBin::libs;
use Capture::Tiny    qw{capture_stdout};
use File::Temp       ();
use Mojo::File       ();
use Mojo::Util       ();
use Test::MockModule ();

use App::Clod();

my $tmp = File::Temp->newdir;

# The app, with a clod.conf that has these keys too.
sub app_with (%more) {
    my $conf = Mojo::File->new( "$tmp", 'clod.conf' );
    $conf->spew( Mojo::Util::dumper( { bot => 'test-bot', workspace => "$tmp/ws", spokes => ['Test-Org/one'], auth => { trusted_header => 'X-Test-User' }, %more } ) );
    local $ENV{CLOD_CONFIG} = "$conf";
    my $app = App::Clod->new;
    $app->log->level('fatal');
    return $app;
}

my @did;
my $clod = Test::MockModule->new('App::Clod');
$clod->redefine( checkout => sub () { return Mojo::File->new("$tmp") } );
my $deps = Test::MockModule->new('App::Clod::Deps');
$deps->redefine( listdeps         => sub ($dir) { return qw{Foo Bar} } );
$deps->redefine( authordeps       => sub ($dir) { return qw{Dzil::Plugin} } );
$deps->redefine( install          => sub ( $lib, @modules ) { push @did, "install $lib @modules"; return } );
$deps->redefine( install_programs => sub ($lib) { push @did, "programs $lib";                     return } );
$deps->redefine( outdated         => sub ($lib) { return [ { module => 'Foo', version => '1', latest => '2' } ] } );
$deps->redefine( upgrade          => sub ($lib) { push @did, "upgrade $lib"; return [ { module => 'Foo', version => '1', latest => '2' } ] } );
my $assets = Test::MockModule->new('App::Clod::Assets');
$assets->redefine( fetch => sub ( $dir, $ua ) { push @did, "assets $dir"; return ('bootstrap/5.3.8/css/bootstrap.min.css') } );

subtest 'clod deps' => sub {
    my $app = app_with( local_lib => '/bogus/perl5' );
    is( capture_stdout { $app->commands->run(qw{deps install}) }, "downloaded bootstrap/5.3.8/css/bootstrap.min.css\n",                                             'install prints each file of the pages that it downloaded' );
    is( \@did,                                                    [ 'install /bogus/perl5 Dzil::Plugin', 'install /bogus/perl5 Foo Bar', "assets $tmp/ws/assets" ], 'it installs what the checkout needs to build, and then to run, into the local lib, and then downloads the files of the pages' );

    is( capture_stdout { $app->commands->run(qw{deps outdated}) }, "Foo\t1\t2\n", 'outdated prints each module with a newer release, and its versions' );
    @did = ();
    is( capture_stdout { $app->commands->run(qw{deps upgrade}) }, "Foo\t1\t2\n",            'upgrade prints what it upgraded' );
    is( \@did,                                                    ['upgrade /bogus/perl5'], 'in the local lib' );

    # The standards name no critic profile here, so the agent lib gets the
    # tools of the agent alone.
    my $harness = Test::MockModule->new('App::Clod::Harness');
    $harness->redefine( critic_profiles => sub ( $settings, %options ) { return } );
    @did = ();
    capture_stdout { app_with( agent_lib => '/bogus/agent-perl5' )->commands->run(qw{deps install}) };
    like( \@did, [qr{\Ainstall\ /bogus/agent-perl5\ .*\bDist::Conformance\b}], 'install puts Dist::Conformance into the agent lib, so that conformance check of a run loads its current release' );

    my $tasks = Test::MockModule->new('App::Clod::Tasks');
    $tasks->redefine( agent_tools => sub ($config) { return qw{Perl::Critic Perl::Tidy} } );
    @did = ();
    capture_stdout { app_with( local_lib => '/bogus/perl5', agent_lib => '/bogus/agent-perl5' )->commands->run(qw{deps install}) };
    is( \@did, [ 'install /bogus/perl5 Dzil::Plugin', 'install /bogus/perl5 Foo Bar', 'install /bogus/agent-perl5 Perl::Critic Perl::Tidy', 'programs /bogus/agent-perl5', "assets $tmp/ws/assets" ], 'with an agent lib, install fills it with the tools and the programs of the agent too' );
    @did = ();
    capture_stdout { app_with( agent_lib => '/bogus/agent-perl5' )->commands->run(qw{deps install}) };
    is( \@did, [ 'install /bogus/agent-perl5 Perl::Critic Perl::Tidy', 'programs /bogus/agent-perl5', "assets $tmp/ws/assets" ], 'and with an agent lib alone, only it' );
    @did = ();
    capture_stdout { app_with()->commands->run(qw{deps install}) };
    is( \@did, ["assets $tmp/ws/assets"], 'and with neither lib, install still downloads the files of the pages' );

    like( dies { $app->commands->run(qw{deps sideways}) },       qr/\AUsage:\ clod\ deps/,                     'anything else prints the usage' );
    like( dies { app_with()->commands->run(qw{deps outdated}) }, qr/names\ no\ local_lib\ and\ no\ agent_lib/, 'and with neither lib, outdated says so' );
};

done_testing;
