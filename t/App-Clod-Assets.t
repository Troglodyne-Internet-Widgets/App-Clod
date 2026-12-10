#!perl
use 5.040;
no autovivification;
use warnings FATAL => 'all';
use re '/aasx';
use Test2::V0;
use Test2::Plugin::NoWarnings;
use FindBin::libs;
use Digest::SHA     ();
use File::Temp      ();
use MIME::Base64    ();
use Mojo::File      ();
use Mojo::UserAgent ();
use Mojo::Util      ();
use Mojolicious     ();
use Test::Mojo      ();

use App::Clod();
use App::Clod::Assets();

my $tmp = File::Temp->newdir;

sub integrity ($bytes) { return 'sha512-' . MIME::Base64::encode_base64( Digest::SHA::sha512($bytes), q{} ) }

# A CDN that serves %BODY at each path, and counts what it was asked.
my %BODY = ( 'lib/1.0/css/lib.min.css' => 'body { color: red }', 'lib/1.0/css/fonts/lib.woff2' => pack( 'H*', '774f4632000001ff' ) );
my @asked;
my $cdn = Mojolicious->new;
$cdn->log->level('fatal');
$cdn->routes->get('/libs/*asset')->to(
    cb => sub ($c) {
        my $path = $c->stash('asset');
        push @asked, $path;
        my $body = $BODY{$path} // return $c->render( text => 'Not found', status => 404 );
        return $c->render( data => $body );
    }
);
my $ua = Mojo::UserAgent->new;
$ua->server->app($cdn);

subtest fetch => sub {
    my $server = $ua->server->url;
    local $App::Clod::Assets::CDN    = $server->path('/libs')->to_string;
    local %App::Clod::Assets::ASSETS = map { $_ => { path => $_, integrity => integrity( $BODY{$_} ) } } keys %BODY;
    my $dir = Mojo::File->new( "$tmp", 'fetch' );

    is( [ sort( App::Clod::Assets::fetch( $dir, $ua ) ) ], [ sort keys %BODY ], 'the first run downloads every file' );
    for my $path ( sort keys %BODY ) {
        is( $dir->child($path)->slurp,                                      $BODY{$path}, "$path holds what the CDN sent" );
        is( sprintf( '%04o', $dir->child($path)->stat->mode & oct '7777' ), '0644',       'and anybody may read it' );
    }
    is( [ App::Clod::Assets::missing($dir) ], [], 'then none is missing' );

    @asked = ();
    is( [ App::Clod::Assets::fetch( $dir, $ua ) ], [], 'a second run downloads nothing' );
    is( \@asked,                                   [], 'and does not ask the CDN' );

    $dir->child('lib/1.0/css/lib.min.css')->spew('changed');
    is( [ App::Clod::Assets::fetch( $dir, $ua ) ],     ['lib/1.0/css/lib.min.css'],      'a file without its hash is downloaded again' );
    is( $dir->child('lib/1.0/css/lib.min.css')->slurp, $BODY{'lib/1.0/css/lib.min.css'}, 'and replaced' );

    my $bad = Mojo::File->new( "$tmp", 'bad' );
    local $App::Clod::Assets::ASSETS{'lib/1.0/css/lib.min.css'}{integrity} = integrity('something else');
    like( dies { App::Clod::Assets::fetch( $bad, $ua ) }, qr{lib[.]min[.]css:\ what\ arrived\ does\ not\ match\ the\ hash}, 'a download that does not match its hash dies, and names the file' );
    ok( !-e $bad->child('lib/1.0/css/lib.min.css'), 'and leaves no file' );
    is( [ map { local ($_) = $_; $_->to_rel($bad)->to_string } $bad->list_tree( { hidden => 1 } )->each ], ['lib/1.0/css/fonts/lib.woff2'], 'nor a temporary one, and the file before it stays' );
    is( [ App::Clod::Assets::missing($bad) ],                                                              ['lib/1.0/css/lib.min.css'],     'so missing names it' );

    local $App::Clod::Assets::ASSETS{'lib/1.0/css/lib.min.css'} = { path => 'lib/1.0/css/gone.css', integrity => integrity('x') };
    my $gone = Mojo::File->new( "$tmp", 'gone' );
    like( dies { App::Clod::Assets::fetch( $gone, $ua ) }, qr{gone[.]css:\ 404\ Not\ Found}, 'a file that the CDN does not have dies with what the CDN said' );
    ok( !-e $gone->child('lib/1.0/css/gone.css'), 'and leaves no file' );

    local $App::Clod::Assets::CDN = 'http://127.0.0.1:1/libs';
    my $down = Mojo::File->new( "$tmp", 'down' );
    like( dies { App::Clod::Assets::fetch( $down, $ua ) }, qr{\AGET\ http://127[.]0[.]0[.]1:1/libs/\S+:\ .*\S\n\z}, 'a CDN that does not answer dies with the URL and the reason, on one line' );
    ok( !-e $down, 'and leaves nothing' );
};

subtest 'the real list' => sub {
    my %seen;
    for my $name ( sort keys %App::Clod::Assets::ASSETS ) {
        my $asset = $App::Clod::Assets::ASSETS{$name};
        like( $asset->{integrity}, qr{\A sha512 - [[:alnum:]+/]{86} == \z}, "$name has an integrity hash of SHA-512" );
        ok( !$seen{ $asset->{path} }++, "and a path of its own: $asset->{path}" );
    }
    is( [ grep { m{/fonts/bootstrap-icons[.]woff2?\z} } map { $_->{path} } values %App::Clod::Assets::ASSETS ], bag { item match qr{woff2\z}; item match qr{woff\z}; end }, 'the fonts of the icons are beside their stylesheet, where it looks for them' );
};

my $CONFIGS = 0;

sub app_with ( $assets, %more ) {
    my $conf = Mojo::File->new( "$tmp", 'clod-' . ++$CONFIGS . '.conf' );
    $conf->spew( Mojo::Util::dumper( { bot => 'test-bot', workspace => "$tmp/ws", assets => "$assets", spokes => ['Test-Org/one'], auth => { trusted_header => 'X-Test-User' }, %more } ) );
    local $ENV{CLOD_CONFIG} = "$conf";
    my $t = Test::Mojo->new('App::Clod');
    $t->app->log->level('fatal');
    return $t;
}

# The URL and the integrity of each stylesheet and script that the page last loaded.
sub loaded ($t) {
    my $dom = $t->tx->res->dom;
    return [ map { [ $_->{href} // $_->{src}, $_->{integrity} ] } $dom->find('link[rel=stylesheet], script[src]')->each ];
}

my %ASSET    = %App::Clod::Assets::ASSETS;
my $cdn_base = $App::Clod::Assets::CDN;
my @user     = ( 'X-Test-User' => 'tester' );

subtest 'the pages, without the copy' => sub {
    my $t = app_with("$tmp/empty");
    $t->get_ok( '/', {@user} )->status_is(200);
    is( loaded($t), [ map { [ "$cdn_base/$ASSET{$_}{path}", $ASSET{$_}{integrity} ] } qw{bootstrap_css icons_css bootstrap_js} ], 'the health page loads each file from the CDN, with its hash' );
    $t->get_ok( '/api/overview', {@user} )->status_is(200);
    my $res = $t->tx->res;
    my ($item) = grep { index( $_->{text}, 'Bootstrap' ) >= 0 } @{ $res->json('/actions') };
    like( $item->{text}, qr{from\ its\ CDN.*bootstrap[.]min[.]css.*clod\ deps\ install}, 'and an action item says that the copy is missing, and how to get it' );
    $t->get_ok("/assets/$ASSET{bootstrap_css}{path}")->status_is( 404, 'a file that is not there is not found' );
};

subtest 'the pages, with the copy' => sub {
    my $dir = Mojo::File->new( "$tmp", 'full' );
    for my $asset ( values %ASSET ) {
        my $file = $dir->child( $asset->{path} );
        $file->dirname->make_path;
        $file->spew("copy of $asset->{path}");
    }
    my $t = app_with($dir);
    $t->get_ok( '/', {@user} )->status_is(200);
    is( loaded($t), [ map { [ "/assets/$ASSET{$_}{path}", $ASSET{$_}{integrity} ] } qw{bootstrap_css icons_css bootstrap_js} ], 'the health page loads each file from the bot, with its hash' );
    $t->get_ok( '/api/overview', {@user} )->status_is(200);
    my $res = $t->tx->res;
    is( [ grep { index( $_->{text}, 'Bootstrap' ) >= 0 } @{ $res->json('/actions') } ], [], 'and no action item is about it' );

    for my $name ( sort keys %ASSET ) {
        $t->get_ok("/assets/$ASSET{$name}{path}")->status_is( 200, "$name is served without a login" );
        $t->content_is("copy of $ASSET{$name}{path}")->header_is( 'Cache-Control' => 'public, max-age=31536000, immutable', 'for a year' );
    }
    $t->get_ok("/assets/$ASSET{bootstrap_css}{path}")->content_type_like( qr{\A text/css}, 'a stylesheet as CSS' );
    $t->get_ok("/assets/$ASSET{icons_woff2}{path}")->content_type_is( 'font/woff2', 'and a font as a font' );

    $dir->child('other.txt')->spew('not an asset');
    $t->get_ok('/assets/other.txt')->status_is( 404, 'a file of the directory that is not an asset is not served' );
    $t->get_ok('/assets/../clod-1.conf')->status_is( 404, 'nor is a path out of it' );

    my $login = app_with( $dir, github_oauth => { client_id => 'test-client', client_secret => 'test-client-secret' }, secrets => ['test-secret'], authorized_users => ['alice'], auth => { user => 'admin', password_sha256 => Digest::SHA::sha256_hex('secret') } );
    $login->get_ok('/login')->status_is(200);
    is( loaded($login), [ [ "/assets/$ASSET{bootstrap_css}{path}", $ASSET{bootstrap_css}{integrity} ] ], 'the login page loads Bootstrap from the bot too' );
    $login->get_ok("/assets/$ASSET{bootstrap_css}{path}")->status_is( 200, 'and the login lets it through' );
};

done_testing;
