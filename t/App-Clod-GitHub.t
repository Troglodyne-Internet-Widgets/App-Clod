#!perl
use 5.040;
no autovivification;
use warnings FATAL => 'all';
use re '/aasx';
use Test2::V0;
use Test2::Plugin::NoWarnings;
use FindBin::libs;
use Mojolicious();

use App::Clod::GitHub();

# A fake of the GitHub API, served in this process.
my %seen;
my $app = Mojolicious->new;
$app->log->level('fatal');
my $api = $app->routes->under( sub ($c) { $seen{auth} = $c->req->headers->authorization; 1 } );
$api->get(
    '/notifications' => sub ($c) {
        if ( ( $c->req->headers->if_modified_since // q{} ) eq 'then' ) {
            return $c->rendered(304);
        }
        my $headers = $c->res->headers;
        $headers->header( 'X-Poll-Interval' => 90 );
        $headers->header( 'Last-Modified'   => 'now' );
        $headers->header( 'X-OAuth-Scopes'  => 'repo, notifications' );
        my $page = $c->param('page') // 1;
        $c->res->headers->link( '<' . $c->url_for('/notifications')->to_abs->query( page => 2 ) . '>; rel="next"' ) if $page == 1;
        return $c->render( json => [ { id => "t$page" } ] );
    }
);
$api->get(
    '/repos/Test-Org/one/contents/*file' => sub ($c) {
        return $c->render( json => { message => 'Not Found' }, status => 404 ) if $c->param('file') ne 'there.txt';
        $seen{accept} = $c->req->headers->accept;
        $seen{ref}    = $c->param('ref');
        return $c->render( text => 'raw content' );
    }
);
$api->get(
    '/repos/Test-Org/one/git/trees/*ref' => sub ($c) {
        return $c->render( json => { tree => [ { path => 'a', sha => 'sha-a' }, { path => 'b/c', sha => 'sha-c' } ] } );
    }
);
$api->get(
    '/search/issues' => sub ($c) {
        $seen{q}        = $c->param('q');
        $seen{per_page} = $c->param('per_page');
        my $count = index( $c->param('q'), 'many' ) >= 0 ? $App::Clod::GitHub::SEARCH_MAX : 1;
        my @items = map { { number => $_ } } 1 .. ( $c->param('per_page') == 1 ? 1 : $count );
        return $c->render( json => { total_count => $count, incomplete_results => Mojo::JSON::true,  items => \@items } ) if index( $c->param('q'), 'slow' ) >= 0;
        return $c->render( json => { total_count => $count, incomplete_results => Mojo::JSON::false, items => \@items } );
    }
);
$api->post(
    '/graphql' => sub ($c) {
        $seen{graphql} = $c->req->json;
        return $c->render( json => { errors => [ { message => 'Could not resolve to a node' }, { message => 'and one more' } ] } ) if $c->req->json->{variables}{id} eq 'PR_gone';
        return $c->render( json => { data   => { pullRequest => { isDraft => Mojo::JSON::true } } } );
    }
);
$api->get(
    '/repos/Test-Org/one/compare/*range' => sub ($c) {
        my $url = $c->req->url;
        $seen{range} = $url->path->to_string;
        return $c->render( json => { message  => 'Not Found' }, status => 404 ) if index( $c->param('range'), 'refs/tags/9.999' ) >= 0;
        return $c->render( json => { ahead_by => 1, commits => [ { sha => 'abc' } ] } );
    }
);
$api->get( '/repos/Test-Org/one' => sub ($c) { return $c->render( json => { message => 'Bad credentials' }, status => 401 ) } );
$api->get( '/users/Test-Org'     => sub ($c) { return $c->render( json => { login   => 'Test-Org', type => 'Organization' } ) } );
$api->get( '/users/a-person'     => sub ($c) { return $c->render( json => { login   => 'a-person', type => 'User' } ) } );
$api->get( '/users/no-type'      => sub ($c) { return $c->render( json => { login   => 'no-type' } ) } );
$api->get( '/users/gone'         => sub ($c) { return $c->render( json => { message => 'Not Found' }, status => 404 ) } );

$api->post(
    '/*subject/reactions' => sub ($c) {
        my $url = $c->req->url;
        $seen{reacted} = [ $url->path->to_string, $c->req->json->{content} ];
        return $c->render( json => { content => $c->req->json->{content} }, status => 201 );
    }
);

# Answers each request with the next status of its queue, and then with 200.
my %flaky;
$api->any(
    '/flaky' => sub ($c) {
        $seen{flaky}{ $c->req->method }++;
        my $status = shift @{ $flaky{ $c->req->method } // [] } // 200;
        return $c->render( json => { message => "status $status" }, status => $status );
    }
);

my $gh = App::Clod::GitHub->new( token => 'test-token' );
$gh->ua->server->app($app);
my $server = $gh->ua->server->url;
$gh->api( $server->to_string =~ s{/\z}{}r );

subtest notifications => sub {
    my ( $threads, $meta ) = $gh->notifications;
    is( [ map { $_->{id} } @$threads ], [qw{t1 t2}],                                                                      'every page of threads comes back' );
    is( $meta,                          { last_modified => 'now', poll_interval => 90, scopes => 'repo, notifications' }, 'with the polling and scope headers' );
    is( $seen{auth},                    'Bearer test-token',                                                              'the token goes as a bearer token' );
    my ($none) = $gh->notifications('then');
    is( $none, [], 'a 304 gives no threads, and does not die' );
};

subtest file => sub {
    is( $gh->file(qw{Test-Org/one there.txt main}), 'raw content',                     'a file comes back raw' );
    is( $seen{accept},                              'application/vnd.github.raw+json', 'because it asks for raw' );
    is( $seen{ref},                                 'main',                            'at the ref it was given' );
    is( $gh->file( 'Test-Org/one', 'missing.txt' ), undef,                             'a missing file is undef, not an error' );
};

subtest account_type => sub {
    is( $gh->account_type('Test-Org'), 'Organization', 'an organization is an Organization' );
    is( $gh->account_type('a-person'), 'User',         'and a user is a User, as GitHub spells them' );
    like( dies { $gh->account_type('no-type') }, qr/no\ type\ for\ the\ account\ no-type/, 'an answer with no type dies, and names the account' );
    ok( dies { $gh->account_type('gone') }, 'and so does an account that GitHub does not know' );
};

subtest tree => sub {
    my $tree = $gh->tree( 'Test-Org/one', 'main' );
    is( [ sort keys %$tree ], [ 'a', 'b/c' ], 'the tree is keyed by path' );
    is( $tree->{'b/c'}{sha},  'sha-c',        'and keeps each blob SHA' );
};

subtest compare => sub {
    is( $gh->compare(qw{Test-Org/one refs/tags/0.006 feature/x}), { ahead_by => 1, commits => [ { sha => 'abc' } ] },              'a comparison comes back as GitHub answers it' );
    is( $seen{range},                                             '/repos/Test-Org/one/compare/refs%2Ftags%2F0.006...feature%2Fx', 'with each ref escaped, so that a slash in it does not split the range' );
    is( $gh->compare(qw{Test-Org/one refs/tags/9.999 main}),      undef,                                                           'a ref that is not there is undef, not an error' );
};

subtest search_issues => sub {
    my $found = $gh->search_issues('user:Test-Org is:issue is:open');
    is( [ map { $_->{number} } @$found ], [1],                              'the items of the search' );
    is( $seen{q},                         'user:Test-Org is:issue is:open', 'of the query as given' );
    like( dies { $gh->search_issues('user:Test-Org many') }, qr/finds\ more\ than\ 1000\ items/, 'and a search that finds more than GitHub returns dies, because its count would be too low' );
};

subtest search_count => sub {
    is( $gh->search_count('user:Test-Org is:issue is:open'), 1,                                'the count of the search' );
    is( $seen{q},                                            'user:Test-Org is:issue is:open', 'of the query as given' );
    is( $seen{per_page},                                     1,                                'from a page of one item, because only the total_count counts' );
    is( $gh->search_count('user:Test-Org many'),             $App::Clod::GitHub::SEARCH_MAX,   'and as many as a search returns at most, which does not die, because GitHub counts them all' );
    like( dies { $gh->search_count('user:Test-Org slow') }, qr/timed\ out/, 'a search whose results are incomplete dies, because its count can be too low' );
};

subtest graphql => sub {
    is( $gh->mark_draft('PR_one'), { pullRequest => { isDraft => Mojo::JSON::true } }, 'a mutation returns the data of the answer' );
    like( $seen{graphql}, { query => qr/convertPullRequestToDraft/, variables => { id => 'PR_one' } }, 'and posts the query with its variables' );
    $gh->mark_ready('PR_one');
    like( $seen{graphql}{query}, qr/markPullRequestReadyForReview/, 'a draft is made ready with its own mutation' );
    is( dies { $gh->mark_ready('PR_gone') },                              "GitHub GraphQL: Could not resolve to a node; and one more\n", 'an answer with errors dies with each of them, though its status is 200' );
    is( App::Clod::GitHub::graphql_url('https://api.github.test'),        'https://api.github.test/graphql',                             'the GraphQL API of github.com is beside its REST API' );
    is( App::Clod::GitHub::graphql_url('https://forge.test.test/api/v3'), 'https://forge.test.test/api/graphql',                         'and that of an Enterprise Server replaces /api/v3' );
};

subtest react => sub {
    $gh->react( 'Test-Org/one', 18 );
    is( $seen{reacted}, [ '/repos/Test-Org/one/issues/18/reactions', 'eyes' ], 'a reaction goes on the issue, eyes by default' );
    $gh->react( 'Test-Org/one', 18, '+1', "${server}repos/Test-Org/one/issues/18" );
    is( $seen{reacted}, [ '/repos/Test-Org/one/issues/18/reactions', '+1' ], 'and so does one whose comment is the issue itself' );
    $gh->react( 'Test-Org/one', 18, 'eyes', "${server}repos/Test-Org/one/issues/comments/71" );
    is( $seen{reacted}, [ '/repos/Test-Org/one/issues/comments/71/reactions', 'eyes' ], 'one with a comment goes on that comment' );
    $gh->react( 'Test-Org/one', 18, 'eyes', "${server}repos/Test-Org/one/pulls/comments/73" );
    is( $seen{reacted}, [ '/repos/Test-Org/one/pulls/comments/73/reactions', 'eyes' ], 'and one with a line comment on that line comment' );

    my $enterprise = App::Clod::GitHub->new( token => 'test-token', api => "${server}api/v3", ua => $gh->ua );
    $enterprise->react( 'Test-Org/one', 18, 'eyes', 'https://forge.test.test/api/v3/repos/Test-Org/one/issues/comments/71' );
    is( $seen{reacted}, [ '/api/v3/repos/Test-Org/one/issues/comments/71/reactions', 'eyes' ], 'under the API base, whose path an Enterprise Server prefixes' );
};

subtest request => sub {
    is( dies { $gh->repo('Test-Org/one') }, "GitHub GET /repos/Test-Org/one: 401 Bad credentials\n", 'an error status dies with the status and the message, and no file or line' );

    my $refused = dies { $gh->repo('Test-Org/one') };
    my $missing = dies { $gh->get('/repos/Test-Org/one/contents/missing.txt') };
    ok( App::Clod::GitHub::is_unauthorized($refused),  'a 401 is a refused token' );
    ok( !App::Clod::GitHub::is_unauthorized($missing), 'a 404 is not' ) or diag $missing;

    local @App::Clod::Retry::DELAYS = ( 0, 0, 0 );
    my $nowhere = App::Clod::GitHub->new( token => 'test-token', api => 'http://127.0.0.1:1', timeout => 2 );
    my $silent;
    my $tries = warnings {
        $silent = dies { $nowhere->repo('Test-Org/one') }
    };
    is( scalar @$tries, 3,                                                                                     'a GET with no answer at all is tried four times' );
    is( $silent,        "GitHub GET http://127.0.0.1:1/repos/Test-Org/one: no response: Connection refused\n", 'no answer at all dies differently from an error status, and no file or line' );
    ok( !App::Clod::GitHub::is_unauthorized($silent), 'and is not a refused token' );
    local $ENV{GH_TOKEN};
    like( dies { App::Clod::GitHub->new->token }, qr{GH_TOKEN\ is\ not\ set}, 'no token dies when it is first needed' );
};

subtest 'when GitHub fails for a moment' => sub {
    local @App::Clod::Retry::DELAYS = ( 0, 0, 0 );
    my $try = sub ( $method, @statuses ) {
        %flaky = ( $method => [@statuses] );
        delete $seen{flaky};
        my $answer;
        my $said = warnings {
            $answer = eval { $gh->request( $method => '/flaky', json => {} )->code } // $@
        };
        return ( $answer, $seen{flaky}{$method}, scalar @$said );
    };

    is( [ $try->( GET => 500, 502 ) ], [ 200, 3, 2 ], 'a GET is tried again after any server error, and says so each time' );
    is( [ $try->( POST => 502, 503, 504 ) ], [ 200, 4, 3 ], 'a POST is tried again after an error of the proxy in front of GitHub' );
    my ( $error, $count ) = $try->( POST => 500 );
    is( [ $error, $count ], [ "GitHub POST /flaky: 500 status 500\n", 1 ], 'but not after a 500, which GitHub can answer to a POST that it did' );
    is( [ ( $try->( GET => 404 ) )[ 0, 1 ] ],                [ "GitHub GET /flaky: 404 status 404\n", 1 ], 'and an error that is no server error gets no second try' );
    is( [ ( $try->( GET => 503, 503, 503, 503 ) )[ 0, 1 ] ], [ "GitHub GET /flaky: 503 status 503\n", 4 ], 'after four tries, it dies with the last error' );
};

done_testing;
