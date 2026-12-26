package App::Clod::Replica;

# ABSTRACT: Build the image of a host of the bot, to run a job of a checkout in a container

use 5.040;
no autovivification;
use warnings FATAL => 'all';
use re '/aasx';

use Config     ();
use File::Temp ();

use App::Clod        ();
use App::Clod::Deps  ();
use App::Clod::Spoke ();

# podman, found on the PATH.  A test points it at a fake.  This is the CLI and
# not the REST API, because the API needs a podman service running as the
# account, and the CLI needs nothing.
our @PODMAN = ('podman');

# The name of the image.
our $IMAGE = 'localhost/clod-replica';

# Seconds that a build may take: apt and install_needed fetch from the network.
our $TIMEOUT = 1800;

=func build

C<($checkout)>.  Builds the image C<$IMAGE> from F<share/replica> and a clone
of the git checkout C<$checkout>, default L<App::Clod/checkout>.  The clone
has what C<$checkout> committed, on the branch that it has checked out, and
nothing that it did not commit.  git reads the checkout through an
C<upload-pack> that trusts it, as L<App::Clod::Spoke/upload_pack> gives it,
so an account can build from a checkout that another account owns, such as
the agent from the checkout of the bot.  The build mounts the perl that runs this,
read-only, at the same path, and so must each container of the image.  So the
host and the image share one perl, and the image installs into its own local
lib only what the clone needs and that perl lacks.

Returns Str, what podman printed.  Dies when there is no checkout, and as
L<App::Clod::Deps/run> dies when git or podman fails.

    print App::Clod::Replica::build();

=cut

sub build ( $checkout = App::Clod::checkout() ) {
    die "There is no checkout to build the replica from\n" if !defined $checkout;
    my $context = File::Temp->newdir;
    my $upload  = App::Clod::Spoke::upload_pack( App::Clod::Spoke::git_dir("$checkout") );
    App::Clod::Deps::run( {}, qw{git clone --quiet --no-local -u}, $upload, "$checkout", "$context/App-Clod" );
    for my $file ( App::Clod::share_dir()->child('replica')->list->each ) {
        $file->copy_to("$context");
    }
    my $perl = $Config::Config{prefix};
    return App::Clod::Deps::run( { merge => 1, timeout => $TIMEOUT }, @PODMAN, 'build', '--volume', "$perl:$perl:ro", '--build-arg', "PERL_PREFIX=$perl", '--tag', $IMAGE, "$context" );
}

1;

=head1 SYNOPSIS

    use App::Clod::Replica ();

    App::Clod::Replica::build('/path/to/App-Clod');

=head1 DESCRIPTION

A replica is a container that is one host of the bot: the two accounts of
the clod recipe of trog-provisioner, its workspace, its sudoers file and its
worker unit, each with the same modes, groups and umask.  It holds no token.
So the worker of a replica can run a job of a checkout that the agent
changed, and a fault of the modes or the accounts shows there as it does on
the host.

Rootless podman builds and runs it, as any account that has subordinate ids
in F</etc/subuid> and F</etc/subgid>, and lingering, so that the agent can
rebuild the image from its own clone.  F<metamerge.yml> names the packages.

Each file of F<share/replica> says what of the recipe it mirrors.  A change to
the recipe needs the same change there.

=cut
