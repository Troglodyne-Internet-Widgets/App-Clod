#!perl
use 5.040;
no autovivification;
use warnings FATAL => 'all';
use re '/aasx';
use Test2::V0;
use Test2::Plugin::NoWarnings;
use FindBin::libs;
use Digest::SHA      ();
use File::Temp       ();
use Mojo::File       ();
use Mojo::URL        ();
use Mojo::UserAgent  ();
use Mojo::Util       ();
use Mojolicious      ();
use Test::Mojo       ();
use Test::MockModule ();

use App::Clod();
use App::Clod::Tasks();

my $tmp = File::Temp->newdir;

my $AVATAR = 'https://avatars.githubusercontent.com/u/1?v=4';
my %users  = (
    alice => { login => 'alice', avatar_url => $AVATAR },
    bob   => { login => 'bob',   avatar_url => $AVATAR },
    carol => { login => 'carol', avatar_url => $AVATAR },
    dave  => { login => 'dave',  avatar_url => 'https://elsewhere.test/dave.png' },
    erin  => { login => 'erin',  avatar_url => $AVATAR },
);
my %code_of   = map { ( "code-$_"         => $_ ) } keys %users;
my %holder_of = map { ( "Bearer token-$_" => $_ ) } keys %users;
my %members   = ( 'Test-Org' => { carol => 1, dave => 1 } );
my %types     = ( 'test-org' => 'Organization', 'other-org' => 'Organization', map { ( $_ => 'User' ) } keys %users );
my @calls;

# A fake of GitHub: the token endpoint of the web side, and the user and the
# organization members of the API.  A code of the form code-LOGIN trades for the
# token token-LOGIN, which is the token of that user.
my $fake = Mojolicious->new;
$fake->log->level('fatal');
my $r = $fake->routes;
$r->post('/login/oauth/access_token')->to(
    cb => sub ($c) {
        my $in = $c->req->json;
        push @calls, [ 'token', $c->req->headers->authorization, $c->req->headers->accept ];
        my $login = $code_of{ $in->{code} // q{} };
        return $c->render( json => { error => 'bad_verification_code' } ) if !$login || $in->{client_id} ne 'test-client' || $in->{client_secret} ne 'test-client-secret';
        $c->render( json => { access_token => "token-$login", token_type => 'bearer' } );
    }
);
$r->get('/user')->to(
    cb => sub ($c) {
        push @calls, [ 'user', $c->req->headers->authorization ];
        my $login = $holder_of{ $c->req->headers->authorization // q{} };
        my $user  = $users{ $login                              // q{} } // return $c->render( json => { message => 'Bad credentials' }, status => 401 );
        $c->render( json => $user );
    }
);
$r->get('/users/:login')->to(
    cb => sub ($c) {
        push @calls, [ 'account', $c->req->headers->authorization, $c->param('login') ];
        my $type = $types{ lc $c->param('login') } // return $c->render( json => { message => 'Not Found' }, status => 404 );
        $c->render( json => { login => $c->param('login'), type => $type } );
    }
);
$r->get('/orgs/:org/members/:login')->to(
    cb => sub ($c) {
        push @calls, [ 'member', $c->req->headers->authorization, $c->param('org'), $c->param('login') ];
        return $c->rendered(204) if $members{ $c->param('org') }{ $c->param('login') };
        $c->render( json => { message => 'Not Found' }, status => 404 );
    }
);

my $fake_ua = Mojo::UserAgent->new;
$fake_ua->server->app($fake);
my $api    = $fake_ua->server->url->to_string =~ s{/\z}{}r;
my $github = Test::MockModule->new('App::Clod::GitHub');
$github->redefine( new => sub ( $class, %args ) { $github->original('new')->( $class, %args, api => $api, token => 'bot-token', ua => $fake_ua ) } );

my $CONFIGS = 0;

sub app_with (%config) {
    my $conf = Mojo::File->new( "$tmp", 'clod-' . ++$CONFIGS . '.conf' );
    $conf->spew( Mojo::Util::dumper( { bot => 'test-bot', workspace => "$tmp/ws", spokes => ['Test-Org/one'], auth => { user => 'admin', password_sha256 => Digest::SHA::sha256_hex('secret') }, github_web => $api, github_api => $api, %config } ) );
    local $ENV{CLOD_CONFIG} = "$conf";
    my $t = Test::Mojo->new('App::Clod');
    $t->app->log->level('fatal');
    return $t;
}

my %oauth = ( github_oauth => { client_id => 'test-client', client_secret => 'test-client-secret' }, secrets => ['test-secret'], authorized_users => ['alice'], owners => ['Test-Org'] );

# What the login page says about who may come in, with the whitespace of the template taken out.
sub who_text ($t) { return $t->tx->res->dom->at('#who')->all_text =~ s/\s+/ /gr =~ s/\A\s|\s\z//gr }

# Where the last answer sent the tester.
sub redirect_to ($t) {
    my $headers = $t->tx->res->headers;
    return Mojo::URL->new( $headers->location );
}

# Runs $code with the sessions of $t lasting $seconds, and puts back what they lasted.
sub with_max_age ( $t, $seconds, $code ) {
    my $config = $t->app->clod_config;
    my $was    = $config->{session_max_age};
    $config->{session_max_age} = $seconds;
    my $done = eval { $code->(); 1 };
    my $err  = $@;
    $config->{session_max_age} = $was;
    die $err if !$done;
    return;
}

# Logs in as $login, through the whole round trip, and returns the tester.
sub log_in ( $t, $login ) {
    $t->get_ok('/login/github')->status_is(302);
    my $state = redirect_to($t)->query->param('state');
    $t->get_ok("/login/github/callback?code=code-$login&state=$state");
    return $t;
}

my $t = app_with(%oauth);

subtest 'the login page, and who may come in' => sub {
    $t->get_ok('/login')->status_is(200);
    $t->text_is( '#github-login' => 'Log in with GitHub', 'a button that logs in with GitHub' );
    is( who_text($t), 'Members of the organization Test-Org can log in here. These users can log in here: alice.', 'it names the organization of owners, and the users of authorized_users' );
    $t->element_exists( 'a#github-login[href="/login/github"]', 'which the button leads to' );

    my $two = app_with( %oauth, owners => [qw{Test-Org Other-Org}], authorized_users => [] );
    $two->get_ok('/login');
    is( who_text($two), 'Members of the organization Test-Org can log in here. Members of the organization Other-Org can log in here.', 'every organization is named, and no list of users when authorized_users is empty' );
    my $nobody = app_with( %oauth, owners => [], authorized_users => [] );
    $nobody->get_ok('/login');
    is( who_text($nobody), 'Nobody can log in here, because the configuration names no organization and no user.', 'a configuration that lets nobody in says so' );
};

subtest 'an owner that is a user' => sub {
    my $mixed = app_with( %oauth, owners => [qw{Test-Org erin Alice}] );
    @calls = ();
    $mixed->get_ok('/login')->status_is(200);
    is( who_text($mixed),                                         'Members of the organization Test-Org can log in here. These users can log in here: alice, erin.', 'a user of owners is named with the users and not as an organization, and once with no regard to case' );
    is( [ map { $_->[2] } grep { $_->[0] eq 'account' } @calls ], [qw{Test-Org erin Alice}],                                                                         'GitHub was asked the type of each owner' );
    is( [ map { $_->[1] } grep { $_->[0] eq 'account' } @calls ], [ ('Bearer bot-token') x 3 ],                                                                      'with the token of the bot' );
    @calls = ();
    $mixed->get_ok('/login');
    is( [ grep { $_->[0] eq 'account' } @calls ], [], 'and is not asked again by the same process' );

    @calls = ();
    log_in( $mixed, 'erin' );
    $mixed->status_is( 302, 'that user logs in' )->header_is( Location => '/' );
    ok( !( grep { $_->[0] eq 'member' } @calls ), 'with no question about a membership' );

    my $upper = app_with( %oauth, owners => ['ERIN'], authorized_users => [] );
    log_in( $upper, 'erin' );
    $upper->status_is( 302, 'and the case of the login in owners does not matter, as it does not to GitHub' );

    my $other = app_with( %oauth, owners => ['erin'], authorized_users => [] );
    log_in( $other, 'bob' );
    $other->status_is( 403, 'another user does not get in because of a user of owners' );
};

subtest 'an owner whose type GitHub does not say' => sub {
    my $ghost = app_with( %oauth, owners => [qw{Test-Org Ghost}] );
    @calls = ();
    $ghost->get_ok('/login')->status_is( 200, 'the page still shows' );
    is( who_text($ghost), 'Members of the organization Test-Org can log in here. The account Ghost can log in here, and so can its members if it is an organization. These users can log in here: alice.', 'and says what fits either kind' );
    @calls = ();
    $ghost->get_ok('/login');
    is( [ map { $_->[2] } grep { $_->[0] eq 'account' } @calls ], ['Ghost'], 'the next page asks GitHub again about that owner only' );
};

subtest 'a visit without a session' => sub {
    $t->get_ok('/')->status_is(302)->header_is( Location => '/login', 'goes to the login page' );
    $t->get_ok('/minion')->status_is( 302, 'also Minion::Admin' )->header_is( Location => '/login' );
    $t->get_ok('/api/overview')->status_is( 401, 'the JSON gets a 401, which a script can read' );
    $t->post_ok( '/act/self/update' => { 'X-Clod-Action' => 'yes' } )->status_is( 401, 'and so does an action' );
};

subtest 'the redirect to GitHub' => sub {
    $t->get_ok('/login/github')->status_is(302);
    my $url = redirect_to($t);
    is( $url->path->to_string, '/login/oauth/authorize', 'goes to the authorize page' );
    my $query = $url->query;
    is( $query->param('client_id'), 'test-client', 'with the client id' );
    like( $query->param('state'),        qr/\A[\w-]{20,}\z/,                                        'and a random state' );
    like( $query->param('redirect_uri'), qr{\Ahttps://127[.]0[.]0[.]1:\d+/login/github/callback\z}, 'and the callback on the host of the request' );
    is( $query->param('scope'), undef, 'it asks for no scope' );

    my $first = $query->param('state');
    $t->get_ok('/login/github')->status_is(302);
    isnt( redirect_to($t)->query->param('state'), $first, 'each login has a state of its own' );
};

subtest 'a state that is wrong, missing or used' => sub {
    $t->reset_session;
    $t->get_ok('/login/github/callback?code=code-alice&state=forged')->status_is( 400, 'no login started, so any state is wrong' );
    $t->get_ok('/login/github')->status_is(302);
    my $state = redirect_to($t)->query->param('state');
    $t->get_ok('/login/github/callback?code=code-alice&state=forged')->status_is( 400, 'a wrong state is refused' );
    $t->get_ok("/login/github/callback?code=code-alice&state=$state")->status_is( 400, 'and it used up the state, so the right one is too late' );
    $t->content_like( qr/Try\ again/, 'the page says so' );
    $t->get_ok('/login/github')->status_is(302);
    $t->get_ok('/login/github/callback?code=code-alice')->status_is( 400, 'a callback with no state is refused' );
    $t->get_ok('/')->status_is( 302, 'and nobody is logged in' );
};

subtest 'a login that fails at GitHub' => sub {
    $t->reset_session;
    log_in( $t, 'nobody' );
    $t->status_is( 502, 'a code that GitHub refuses is a 502' );
    $t->get_ok('/')->status_is( 302, 'and logs nobody in' );
};

subtest 'an outsider' => sub {
    $t->reset_session;
    @calls = ();
    log_in( $t, 'bob' );
    $t->status_is(403);
    $t->text_like( '#notice' => qr/\Abob\ may\ not\ log\ in\ here/, 'the page names the login, and says why' );
    $t->get_ok('/')->status_is( 302, 'and the session holds nothing' );
    is( [ map { $_->[0] } @calls ], [qw{token user member}], 'GitHub was asked about the organization, with one request for each' );
};

subtest 'an authorized user' => sub {
    $t->reset_session;
    @calls = ();
    log_in( $t, 'alice' );
    $t->status_is(302)->header_is( Location => '/' );
    ok( !( grep { $_->[0] eq 'member' } @calls ), 'authorized_users decides first, so GitHub is not asked about organizations' );
    my %call = map { $_->[0] => $_ } @calls;
    is( $call{token}[1], undef,                'the bot token is not sent to the token endpoint' );
    is( $call{token}[2], 'application/json',   'and the answer is asked in JSON' );
    is( $call{user}[1],  'Bearer token-alice', 'GET /user uses the token of the person' );

    $t->get_ok('/')->status_is(200);
    $t->element_exists( 'nav img[alt="alice"][src="' . $AVATAR . '"]',      'the header shows the avatar, with the login as its text' );
    $t->element_exists( 'nav form[method="post"][action="/logout"] button', 'and a Logout button, in a form that posts' );
    $t->text_like( 'nav form button' => qr/Logout/ );
    $t->get_ok('/api/overview')->status_is( 200, 'the JSON is open to the session' );
};

subtest 'a member of an organization of owners' => sub {
    $t->reset_session;
    @calls = ();
    log_in( $t, 'carol' );
    $t->status_is(302);
    my ($member) = grep { $_->[0] eq 'member' } @calls;
    is( [ @$member[ 1 .. 3 ] ], [ 'Bearer bot-token', 'Test-Org', 'carol' ], 'GitHub is asked with the token of the bot' );
    $t->get_ok('/')->status_is(200)->element_exists('nav img[alt="carol"]');

    $t->reset_session;
    log_in( $t, 'dave' );
    $t->get_ok('/')->status_is(200)->element_exists_not( 'nav img', 'an avatar from another host is not shown' );
    $t->element_exists( 'nav form#logout', 'but the Logout button is' );
};

subtest 'a session that is too old' => sub {
    $t->reset_session;
    log_in( $t, 'alice' );
    $t->get_ok('/')->status_is(200);
    with_max_age(
        $t, 0,
        sub {
            $t->get_ok('/')->status_is(302)->header_is( Location => '/login/github', 'goes back through GitHub' );
            $t->get_ok('/api/work')->status_is( 401, 'and the JSON is refused' );
            $t->get_ok('/login')->status_is( 200, 'the login page is open' );
        }
    );
};

subtest 'a person who left the organization' => sub {
    $t->reset_session;
    log_in( $t, 'carol' );
    delete $members{'Test-Org'}{carol};
    $t->get_ok('/')->status_is( 200, 'keeps the session until it is too old' );
    with_max_age( $t, 0, sub { $t->get_ok('/')->status_is(302)->header_is( Location => '/login/github' ) } );
    log_in( $t, 'carol' );
    $t->status_is( 403, 'and then GitHub is asked again, and the person gets in no more' );
    $members{'Test-Org'}{carol} = 1;
};

subtest logout => sub {
    $t->reset_session;
    log_in( $t, 'alice' );
    $t->get_ok('/logout')->status_is( 404, 'a GET does not log out' );
    $t->get_ok('/')->status_is( 200, 'and the person is still logged in' );
    $t->post_ok('/logout')->status_is( 403, 'a POST with no header, as another site would send it, does not either' );
    $t->get_ok('/')->status_is(200);
    $t->post_ok( '/logout' => { 'X-Clod-Action' => 'yes' } )->status_is(200)->text_is( '#github-login' => 'Log in with GitHub', 'a POST with the header shows the login page' );
    $t->get_ok('/')->status_is( 302, 'and ends the session' )->header_is( Location => '/login' );
};

subtest 'the buttons keep their header' => sub {
    $t->reset_session;
    log_in( $t, 'alice' );
    $t->post_ok('/act/self/update')->status_is( 403, 'a logged-in POST with no header is refused' );
    $t->post_ok( '/act/jobs/1/ignore' => { 'X-Clod-Action' => 'yes' } )->status_is( 404, 'and with it, it reaches the action' );
};

subtest 'viewer, and the jobs that it names' => sub {
    $t->reset_session;
    log_in( $t, 'carol' );
    $t->app->routes->get( '/_who' => sub ($c) { $c->render( text => $c->viewer // 'nobody' ) } );
    $t->get_ok('/_who')->content_is( 'carol', 'the viewer is the GitHub login of the session' );
    with_max_age( $t, 0, sub { $t->get_ok('/_who')->content_is( 'nobody', 'and nobody, once the session is too old' ) } );
    my $config = $t->app->clod_config;
    is( [ App::Clod::Tasks::reviewers( $config, 'carol' ) ], ['carol'], 'a pull request goes to the GitHub login, which is no authorized user' );
    is( [ App::Clod::Tasks::reviewers( $config, undef ) ],   ['alice'], 'and to every authorized user for nobody' );
    my $header = { %$config, auth => { trusted_header => 'X-Test-User' } };
    is( [ App::Clod::Tasks::reviewers( $header, 'carol' ) ], ['alice'], 'with a trusted header, the login is a guess again' );
    is( [ App::Clod::Tasks::reviewers( $header, 'alice' ) ], ['alice'], 'which an authorized user settles' );
};

subtest 'a trusted header wins over the login' => sub {
    my $header = app_with( %oauth, auth => { trusted_header => 'X-Test-User' } );
    $header->get_ok('/')->status_is( 401, 'no header, no page, and no redirect' );
    $header->get_ok( '/' => { 'X-Test-User' => 'someone' } )->status_is(200);
    $header->element_exists_not( 'nav form#logout', 'the header of the proxy gets the page, with no Logout' );
};

subtest 'without github_oauth, basic authentication stays' => sub {
    my $basic = app_with();
    $basic->get_ok('/login')->status_is( 404, 'there is no login page' );
    $basic->get_ok('/')->status_is(401)->header_like( 'WWW-Authenticate' => qr/Basic/ );
    $basic->get_ok('//admin:secret@/')->status_is(200);
    $basic->element_exists_not( 'nav form#logout', 'and no Logout' );
    $basic->post_ok( '/logout' => { 'X-Clod-Action' => 'yes' } )->status_is( 404, 'nor a logout' );
};

subtest 'the cookie' => sub {
    $t->reset_session;
    log_in( $t, 'alice' );
    my $jar    = $t->ua->cookie_jar;
    my $cookie = $jar->all->[0];
    is( $cookie->name, 'clod', 'has the name of the application' );
    $t->get_ok('/login/github');
    my $headers = $t->tx->res->headers;
    like( join( q{;}, $headers->every_header('Set-Cookie')->@* ), qr/SameSite=Lax/i, 'is sent with SameSite=Lax' );
    is( $t->app->secrets,                      ['test-secret'], 'and is signed with the secrets of the configuration' );
    is( $t->app->sessions->default_expiration, 3600,            'and lasts for session_max_age' );
};

done_testing;
