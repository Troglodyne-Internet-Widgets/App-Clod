package App::Clod::Assets;

# ABSTRACT: The files of Bootstrap that the pages load, from the host of the bot

use 5.040;
no autovivification;
use warnings FATAL => 'all';
use re '/aasx';

use Digest::SHA         ();
use File::Slurper::Temp ();
use MIME::Base64        ();
use Mojo::File          ();
use Mojo::UserAgent     ();

# Where each file comes from: $CDN, a slash, and its path.  A test points it at a fake.
our $CDN = 'https://cdnjs.cloudflare.com/ajax/libs';

# Each file by its name, with its path under $CDN and under /assets, and its
# hash in the syntax of the integrity attribute.  The path holds the version,
# so a new version is a new URL, which no cache has.  The icons stylesheet
# finds its fonts at fonts/ beside it, so they keep the layout of the CDN.  A
# test replaces the list.
our %ASSETS = (
    bootstrap_css => {
        path      => 'bootstrap/5.3.8/css/bootstrap.min.css',
        integrity => 'sha512-2bBQCjcnw658Lho4nlXJcc6WkV/UxpE/sAokbXPxQNGqmNdQrWqtw26Ns9kFF/yG792pKR1Sx8/Y1Lf1XN4GKA==',
    },
    bootstrap_js => {
        path      => 'bootstrap/5.3.8/js/bootstrap.bundle.min.js',
        integrity => 'sha512-HvOjJrdwNpDbkGJIG2ZNqDlVqMo77qbs4Me4cah0HoDrfhrbA+8SBlZn1KrvAQw7cILLPFJvdwIgphzQmMm+Pw==',
    },
    icons_css => {
        path      => 'bootstrap-icons/1.13.1/font/bootstrap-icons.min.css',
        integrity => 'sha512-t7Few9xlddEmgd3oKZQahkNI4dS6l80+eGEzFQiqtyVYdvcSG2D3Iub77R20BdotfRPA9caaRkg1tyaJiPmO0g==',
    },
    icons_woff2 => {
        path      => 'bootstrap-icons/1.13.1/font/fonts/bootstrap-icons.woff2',
        integrity => 'sha512-12eBTRRLMRJU3l0kjUoc0ndyCQFmh8EbOneRZC2Q/yZ8EdAAH7MENeN2eVmioA1AduG8b608eljP2wDlx3xEzg==',
    },
    icons_woff => {
        path      => 'bootstrap-icons/1.13.1/font/fonts/bootstrap-icons.woff',
        integrity => 'sha512-yyPIwHNm3QG75/vgKa5oODBUTTDuXODB7pRHmMWJ4BQRNZaiPLb2ReQUCILPAms1CAVr7uoVmWAv1l9NFOPWBw==',
    },
);

# A year: the paths hold the version, so a file under one never changes.
my $CACHE_CONTROL = 'public, max-age=31536000, immutable';

# True when $bytes have the hash of $integrity, such as sha512-<base64>.
my sub matches ( $bytes, $integrity ) {
    my ( $bits, $want ) = $integrity =~ m{\A sha(256|384|512) - (.+) \z} or die "Not an integrity hash of SHA-2: $integrity\n";
    return MIME::Base64::encode_base64( Digest::SHA->new($bits)->add($bytes)->digest, q{} ) eq $want;
}

=func fetch

C<($dir, $ua)>.  Downloads each file of C<%ASSETS> from the CDN into
C<$dir>, at its path, unless C<$dir> has it already with its hash.  It checks
each download against the hash of C<%ASSETS> before it writes it, and writes
it to a temporary file that it then renames, so a failed download leaves no
file behind, and a reader never sees half of one.  The files are mode 0644.
C<$ua> is a L<Mojo::UserAgent>, by default one with a timeout of 30 seconds.

Returns a list of Str, the paths that it downloaded, empty when C<$dir> had
every file.  Dies at the first file that does not arrive, or that does not
match its hash, and names it.  The files before it stay.

    my @fetched = App::Clod::Assets::fetch( $config->{assets} );

=cut

sub fetch ( $dir, $ua = Mojo::UserAgent->new( request_timeout => 30 ) ) {
    my @fetched;
    for my $asset ( sort { $a->{path} cmp $b->{path} } values %ASSETS ) {
        my $file = Mojo::File->new( "$dir", $asset->{path} );
        next if -e $file && matches( $file->slurp, $asset->{integrity} );
        my $url = "$CDN/$asset->{path}";
        my $res = eval { $ua->get($url)->result } // die "GET $url: " . ( $@ =~ s{\s+\z}{}r ) . "\n";
        die "GET $url: " . $res->code . q{ } . ( $res->message // q{} ) . "\n" if !$res->is_success;
        die "GET $url: what arrived does not match the hash $asset->{integrity}, so it is not written\n" if !matches( $res->body, $asset->{integrity} );
        $file->dirname->make_path;
        local $File::Slurper::Temp::FILE_TEMP_PERMS = oct '0644';
        File::Slurper::Temp::write_binary( "$file", $res->body );
        push @fetched, $asset->{path};
    }
    return @fetched;
}

=func install

C<($config)>, F<clod.conf>.  Downloads the files into its C<assets>, as
L</fetch> does, with its C<http_timeout>.

Returns a list of Str, the paths that it downloaded, as L</fetch> does.  Dies
as L</fetch> dies.

    my @fetched = App::Clod::Assets::install($config);

=cut

sub install ($config) {
    return fetch( $config->{assets}, Mojo::UserAgent->new( request_timeout => $config->{http_timeout} ) );
}

=func missing

C<($dir)>.  The paths of the files of C<%ASSETS> that C<$dir> lacks.  It
looks only whether each file is there, and does not read it, because only
L</fetch> writes one, after it checked the hash.

Returns a list of Str, sorted, empty when C<$dir> has every file.

    my @missing = App::Clod::Assets::missing( $config->{assets} );

=cut

sub missing ($dir) {
    my @missing = sort grep { local ($_) = $_; !-e Mojo::File->new( "$dir", $_ ) } map { $_->{path} } values %ASSETS;
    return @missing;
}

=func asset

C<($c, $dir, $name)>, a controller, the directory of the files and a name of
C<%ASSETS>.  Where a page loads the file from, and its hash, as
C<{url, integrity}>.  The URL is under F</assets> when C<$dir> has every file,
and on the CDN when it lacks one, because the icons stylesheet loads its fonts
from beside itself.  The helper C<asset> of L<App::Clod> calls it with the
directory of the configuration.  Dies on a name that C<%ASSETS> does not have.

Returns HashRef.

    my $css = App::Clod::Assets::asset( $c, $config->{assets}, 'bootstrap_css' );

=cut

sub asset ( $c, $dir, $name ) {
    my $asset = $ASSETS{$name} // die "No asset is named $name\n";
    my $url   = missing($dir) ? "$CDN/$asset->{path}" : $c->url_for("/assets/$asset->{path}")->to_string;
    return { url => $url, integrity => $asset->{integrity} };
}

=func serve

C<($c, $dir)>.  Answers F<GET /assets/*file> with the file of C<$dir> at that
path, with a C<Cache-Control> of a year, if the path is one of C<%ASSETS> and
the file is there.  Else it answers 404.  So no other file of C<$dir> is ever
served.

Returns Bool, what L<Mojolicious::Controller/rendered> returns.

    $app->routes->get('/assets/*file')->to( cb => sub ($c) { App::Clod::Assets::serve( $c, $config->{assets} ) } );

=cut

sub serve ( $c, $dir ) {
    my $path = $c->stash('file');
    my $file = Mojo::File->new( "$dir", $path );
    return $c->render( text => 'Not found', status => 404 ) if !( grep { $_->{path} eq $path } values %ASSETS ) || !-e $file;
    $c->res->headers->cache_control($CACHE_CONTROL);
    return $c->reply->file("$file");
}

1;

=head1 SYNOPSIS

=for test_synopsis my ( $config, $c );

    use App::Clod::Assets ();

    App::Clod::Assets::fetch( $config->{assets} );
    my $css = App::Clod::Assets::asset( $c, $config->{assets}, 'bootstrap_css' );

=head1 DESCRIPTION

The health page and the login page use Bootstrap and its icons.  A page that
loads them from a CDN waits for a second host before it can draw, and the
script blocks the parser.  So C<clod deps install>, which the provisioner runs
at setup, downloads them once into the directory C<assets> of F<clod.conf>, and
L<App::Clod> serves them under F</assets>, outside the login, so the login page
can use them too.  The Update button of the page does not download them, so
after an update that changes C<%ASSETS>, the pages load the new files from the
CDN until C<clod deps install> runs again.

C<%ASSETS> holds the version and the hash of each file, and the templates take
both from it through the helper C<asset>.  So a new version is one edit here.
The hash is the one of the C<integrity> attribute, so the browser checks it as
well, on the local file as on the CDN.

Until the files are there, the pages load them from the CDN, and the Overview
tab has an action item that names what is missing.

=cut
