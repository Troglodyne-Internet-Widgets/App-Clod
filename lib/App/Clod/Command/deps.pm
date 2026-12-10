package App::Clod::Command::deps;    ## no critic (NamingConventions::Capitalization) -- Mojolicious runs this package as the command clod deps

# ABSTRACT: Install, list or upgrade the Perl modules of the bot in its local lib, and download the files of its pages

use 5.040;
use warnings FATAL => 'all';
use re '/aasx';
use Mojo::Base 'Mojolicious::Command', -signatures;

use Mojo::UserAgent ();

use App::Clod::Assets ();
use App::Clod::Deps   ();
use App::Clod::Tasks  ();

has description => 'Install, list or upgrade the Perl modules of the bot in its local lib, and download the files of its pages';
has usage       => <<'EOF';
Usage: clod deps install|outdated|upgrade

  install   install every module that the checkout needs into local_lib,
            the tools of the agent into agent_lib, and the files of
            Bootstrap that the pages load into assets
  outdated  list the modules in either lib that CPAN has a newer release of
  upgrade   install the newest release of each of them
EOF

=method run

C<($what)>, one of C<install>, C<outdated> and C<upgrade>.  Works on
C<local_lib> and C<agent_lib>, each that F<clod.conf> names.  C<install> puts
the modules of the checkout into the first and the
L<App::Clod::Tasks/agent_tools> and the programs of
L<App::Clod::Deps/install_programs> into the second.  Then it downloads the
files of Bootstrap into C<assets>, as L<App::Clod::Assets/fetch> does, with
the C<http_timeout> of F<clod.conf>, and prints the path of each file that it
downloaded.  It does that last, so that a CDN that does not
answer leaves the modules installed.  C<outdated> and C<upgrade> die when
F<clod.conf> names neither lib.  C<install> dies when it installs into
C<local_lib> from no checkout, and as L<App::Clod::Assets/fetch> dies.

    $command->run('outdated');

=cut

sub run ( $self, $what = q{} ) {
    my $config = $self->app->clod_config;
    my @libs   = grep { $config->{$_} } qw{local_lib agent_lib};
    if ( $what eq 'install' ) {
        if ( $config->{local_lib} ) {
            my $checkout = App::Clod::checkout() // die "the bot runs from no checkout, so there is nothing to list the modules of\n";
            App::Clod::Deps::install_deps( $config->{local_lib}, $checkout );
        }
        if ( $config->{agent_lib} ) {
            App::Clod::Deps::install( $config->{agent_lib}, App::Clod::Tasks::agent_tools($config) );
            App::Clod::Deps::install_programs( $config->{agent_lib} );
        }
        my @fetched = App::Clod::Assets::fetch( $config->{assets}, Mojo::UserAgent->new( request_timeout => $config->{http_timeout} ) );
        print {*STDOUT} map { "downloaded $_\n" } @fetched or die "Cannot print: $!\n";
        return;
    }
    if ( $what eq 'outdated' || $what eq 'upgrade' ) {
        die "clod.conf names no local_lib and no agent_lib\n" if !@libs;
        my @found = map { @{ $what eq 'upgrade' ? App::Clod::Deps::upgrade( $config->{$_} ) : App::Clod::Deps::outdated( $config->{$_} ) } } @libs;
        my $lines = join q{}, map { join( "\t", @$_{qw{module version latest}} ) . "\n" } @found;
        print {*STDOUT} $lines or die "Cannot print: $!\n";
        return;
    }
    die $self->usage;
}

1;

=head1 SYNOPSIS

=for test_synopsis BEGIN { die "SKIP: the synopsis is a shell command\n" }

    clod deps install
    clod deps outdated
    clod deps upgrade

=head1 DESCRIPTION

The shell side of L<App::Clod::Deps>.  The clod recipe of trog-provisioner
runs C<clod deps install> as the service user before the units start, so the
local lib holds every module that the checkout needs, and the pages load
Bootstrap from the host of the bot.

=cut
