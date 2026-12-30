package Test::Clod::FakeGitHub;

# ABSTRACT: A fake of the REST and GraphQL sides of GitHub, and of MetaCPAN, for the tests and the replica

use 5.040;
no autovivification;
use warnings FATAL => 'all';
use re '/aasx';

use IPC::Run    ();
use List::Util  ();
use Mojo::File  ();
use Mojo::JSON  ();
use Mojolicious ();

=head1 SYNOPSIS

    my ( @calls, %state );
    my $app = Test::Clod::FakeGitHub::app( state => \%state, calls => \@calls, remote => $remote );
    my $ua  = Mojo::UserAgent->new;
    $ua->server->app($app);

=head1 DESCRIPTION

The fake answers each request from C<%state>, which the caller changes
between requests, and pushes each call that changes something onto
C<@calls>, as C<[ $what, $path, $json ]>.  The git side of GitHub is a
directory of bare repositories, C<$remote>, which L</seed> fills.  A pull
request that the fake opens is in C<opened> of C<%state>, and the fake answers
for it, from a branch of the same repository, until C<pull> of C<%state>
names another.

=func seed

C<($remote, $repo, $name, $text)>.  Makes the bare repository
F<$remote/$repo.git>, with one commit on C<main> that adds the file C<$name>
with C<$text>.  Dies when git fails.

=cut

sub seed ( $remote, $repo, $name, $text ) {
    my $bare = Mojo::File->new($remote)->child("$repo.git");
    $bare->dirname->make_path;
    git( qw{init --quiet --bare --initial-branch=main}, "$bare" );
    my $seed = Mojo::File->new($remote)->sibling( 'seed', $repo )->make_path;
    git( q{-C}, "$seed", qw{init --quiet --initial-branch=main} );
    $seed->child($name)->spew($text);
    git( q{-C}, "$seed", 'add', q{.} );
    git( q{-C}, "$seed", qw{-c user.name=t -c user.email=t@test.test commit --quiet -m seed} );
    git( q{-C}, "$seed", 'push', '--quiet', "$bare", 'main' );
    return;
}

sub git (@args) {
    my ( $out, $err );
    IPC::Run::run( [ 'git', @args ], '>', \$out, '2>', \$err ) or die "git @args: $err";
    return $out;
}

sub path_of ($c) {
    return $c->req->url->path->to_string;
}

=func app

C<(state =E<gt> \%state, calls =E<gt> \@calls, remote =E<gt> $remote)>.  Returns the
Mojolicious app of the fake.  MetaCPAN is under F</metacpan>.  A repository
that the fake makes, through C<POST /orgs/:o/repos>, goes into C<$remote>.

=cut

sub app (%args) {
    my ( $state, $calls, $remote ) = @args{qw{state calls remote}};
    my $app = Mojolicious->new;
    $app->log->level('fatal');
    $app->hook( before_dispatch => sub ($c) { $c->render( json => { message => 'Bad credentials' }, status => 401 ) if $state->{bad_token} } );
    my $r      = $app->routes;
    my $record = sub ($what) {
        return sub ($c) {
            return $c->render( json => { message => 'Server Error' }, status => 500 ) if $state->{"refuse_$what"};
            push @$calls, [ $what, path_of($c), $c->req->json ];
            $c->render( json => $state->{$what} // {}, status => 201 );
        };
    };
    $r->get('/notifications')->to( cb => sub ($c) { $state->{inbox_reads}++; $c->render( json => $state->{threads} // [] ) } );
    $r->patch('/notifications/threads/:id')->to( cb => $record->('read') );
    $r->get('/repos/:o/:n/issues/:num/events')->to( cb => sub ($c) { $c->render( json => $state->{events} // [] ) } );
    $r->get('/repos/:o/:n/issues/:num/comments')->to( cb => sub ($c) { $c->render( json => $state->{issue_comments} // [ { id => 1, user => { login => 'someone' }, body => 'a comment' } ] ) } );
    $r->get('/repos/:o/:n/issues/:num')->to( cb => sub ($c) { $c->render( json => { title => 'The issue', body => 'Please fix it.', user => { login => 'someone' }, state => $state->{closed}{ $c->param('num') } ? 'closed' : 'open' } ) } );
    $r->post('/repos/:o/:n/issues/:num/reactions')->to( cb => $record->('react') );
    $r->get( '/repos/:o/:n/:kind/comments/:id', [ kind => [qw(issues pulls)] ] )->to( cb            => sub ($c) { $c->render( json => { user => { login => $state->{commenter} } } ) } );
    $r->post( '/repos/:o/:n/:kind/comments/:id/reactions', [ kind => [qw(issues pulls)] ] )->to( cb => $record->('react') );
    $r->post('/repos/:o/:n/issues/:num/comments')->to( cb => $record->('comment') );
    $r->post('/repos/:o/:n/issues/:num/assignees')->to( cb => $record->('assign') );
    $r->delete('/repos/:o/:n/issues/:num/assignees')->to( cb => $record->('unassign') );
    $r->get('/repos/:o/:n/pulls/:num/comments')->to( cb => sub ($c) { $c->render( json => $state->{review_comments} // [] ) } );
    $r->get('/repos/:o/:n/pulls/:num/reviews')->to( cb => sub ($c) { $c->render( json => $state->{reviews} // [] ) } );
    $r->post('/repos/:o/:n/pulls/:num/comments/:id/replies')->to( cb => $record->('reply') );
    $r->post('/repos/:o/:n/pulls/:num/reviews')->to(
        cb => sub ($c) {
            push @$calls, [ 'review', path_of($c), $c->req->json ];
            return $c->render( json => { message  => 'Unprocessable' }, status => 422 ) if $state->{refuse_comments} && @{ $c->req->json->{comments} // [] };
            return $c->render( json => { html_url => 'https://test.test/review' } );
        }
    );
    $r->get('/repos/:o/:n/pulls')->to( cb => sub ($c) { $c->render( json => $state->{open_pulls} // [] ) } );
    $r->get('/repos/:o/:n/pulls/:num')->to(
        cb => sub ($c) {
            my $opened = ( $state->{opened} // {} )->{ $c->param('o') . q{/} . $c->param('n') . q{#} . $c->param('num') };
            $c->render( json => $state->{pull} // $opened // { body => 'old body', base => { ref => 'main' }, head => { sha => 'abc' } } );
        }
    );
    $r->patch('/repos/:o/:n/pulls/:num')->to( cb => $record->('update_pull') );
    $r->post('/repos/:o/:n/pulls')->to(
        cb => sub ($c) {
            return $c->render( json => { message => 'Server Error' }, status => 500 ) if $state->{refuse_pull};
            push @$calls, [ 'pull', path_of($c), $c->req->json ];
            my $n    = 100 + scalar grep { $_->[0] eq 'pull' } @$calls;
            my $repo = $c->param('o') . q{/} . $c->param('n');
            my $want = $c->req->json                                                                                                           // {};
            my $sha  = $remote && -d "$remote/$repo.git" ? eval { git( q{-C}, "$remote/$repo.git", 'rev-parse', "refs/heads/$want->{head}" ) } // q{} : q{};
            chomp $sha;
            $state->{opened}{"$repo#$n"} = { number => $n, title => $want->{title}, body => $want->{body}, base => { ref => $want->{base} }, head => { ref => $want->{head}, sha => $sha, repo => { full_name => $repo } } };
            $c->render( json => { number => $n, html_url => "https://test.test/" . $c->param('o') . q{/} . $c->param('n') . "/pull/$n" }, status => 201 );
        }
    );
    $r->get('/repos/:o/:n/contents/*file')->to(
        cb => sub ($c) {
            push @{ $state->{refs}{ $c->param('file') } }, $c->param('ref');
            my $repo = $c->param('o') . q{/} . $c->param('n');
            return $c->render( json => { message => 'API rate limit exceeded' }, status => 403 ) if $state->{files_fail}{$repo};
            my $f = ( $state->{repo_files}{$repo} // {} )->{ $c->param('file') } // $state->{files}{ $c->param('file') };
            defined $f ? $c->render( text => $f ) : $c->render( json => {}, status => 404 );
        }
    );
    $r->get('/repos/:o/:n/git/trees/*ref')->to(
        cb => sub ($c) {
            $c->render( json => { tree => [ map { { path => $_, sha => "sha-$_" } } sort keys %{ $state->{files} // {} } ] } );
        }
    );
    $r->get('/orgs/:o/repos')->to(
        cb => sub ($c) {
            return $c->render( json => { message => 'Not Found' }, status => 404 ) if $state->{org_missing};
            $c->render(
                json => [
                    { full_name => 'Test-Org/one',  fork => Mojo::JSON::false, archived => Mojo::JSON::false },
                    { full_name => 'Test-Org/new',  fork => Mojo::JSON::false, archived => Mojo::JSON::false },
                    { full_name => 'Test-Org/fork', fork => Mojo::JSON::true,  archived => Mojo::JSON::false },
                    { full_name => 'Test-Org/old',  fork => Mojo::JSON::false, archived => Mojo::JSON::true },
                ]
            );
        }
    );
    $r->get('/repos/:o/:n/issues')->to(
        cb => sub ($c) {
            my $repo = $c->param('o') . q{/} . $c->param('n');
            return $c->render( json => { message => 'Not Found' }, status => 404 ) if $state->{issues_fail}{$repo};
            my $list = $state->{issues}{$repo} // [ { number => 5, title => 'Assigned', html_url => 'https://test.test/5', updated_at => 'today' } ];
            push @{ $state->{issue_queries} }, $c->req->params->to_hash;
            $list = [ grep { !$_->{assignee} } @$list ] if ( $c->param('assignee') // q{} ) eq 'none';
            $c->render( json => $list );
        }
    );
    $r->get('/search/issues')->to(
        cb => sub ($c) {
            my $q = $c->param('q');
            push @{ $state->{searches} }, $q;
            my ($owner) = $q =~ m{user:(\S+)};
            return $c->render( json => { message => 'API rate limit exceeded' }, status => 403 ) if $state->{search_fail}{$owner};
            my ($what) = grep { index( $q, $state->{search_kinds}{$_} ) >= 0 } sort keys %{ $state->{search_kinds} // {} };
            push @{ $state->{search_pages} }, $c->param('per_page');
            my @items = grep { $_->{repository_url} =~ m{/repos/\Q$owner\E/} } @{ $state->{found}{ $what // q{} } // [] };
            @items = grep { $_->{repository_url} !~ m{/private\z} } @items if index( $q, 'is:public' ) >= 0;
            $c->render( json => { total_count => scalar @items, items => \@items } );
        }
    );
    $r->get('/repos/:o/:n')->to(
        cb => sub ($c) {
            return $c->render( json => { message => 'Not Found' }, status => 404 ) if $state->{absent}{ $c->param('o') . q{/} . $c->param('n') };
            return $c->render( json => { default_branch => 'main', private => Mojo::JSON::true, visibility => 'private' } ) if $c->param('n') eq 'hidden';
            $c->render( json => { default_branch => 'main', owner => { type => 'Organization', login => $c->param('o') } } );
        }
    );

    # Making a repository puts it on disk, with the README that auto_init writes.
    $r->post('/orgs/:o/repos')->to(
        cb => sub ($c) {
            my $full = $c->param('o') . q{/} . $c->req->json->{name};
            push @$calls, [ 'create', path_of($c), $c->req->json ];
            delete $state->{absent}{$full};
            seed( $remote, $full, 'README.md', "# $full\n" );
            $c->render( json => { full_name => $full, html_url => "https://test.test/$full", default_branch => 'main' }, status => 201 );
        }
    );
    $r->post('/repos/:o/:n/issues')->to(
        cb => sub ($c) {
            push @$calls, [ 'issue', path_of($c), $c->req->json ];
            my @assignees = $state->{drop_assignee} ? () : map { { login => $_ } } @{ $c->req->json->{assignees} // [] };
            $c->render( json => { number => 1, html_url => 'https://test.test/' . $c->param('o') . q{/} . $c->param('n') . '/issues/1', assignees => \@assignees }, status => 201 );
        }
    );

    $r->post('/graphql')->to(
        cb => sub ($c) {
            push @$calls, [ 'graphql', path_of($c), $c->req->json ];
            return search_pulls( $c, $state )                                                               if index( $c->req->json->{query}, q{search(} ) >= 0;
            return $c->render( json => { errors => [ { message => 'Pull request is in clean status' } ] } ) if $state->{refuse_graphql};
            $c->render( json => { data => {} } );
        }
    );

    # A comparison of a tag with the default branch: the commits after the tag that
    # $state->{after_tag} lists for the repository, or 404 for a tag that it does not.
    $r->get('/repos/:o/:n/compare/*range')->to(
        cb => sub ($c) {
            my ( $base, $head ) = split m{\.\.\.}, $c->param('range');
            my $after = $state->{after_tag}{ $c->param('o') . q{/} . $c->param('n') }{$base};
            return $c->render( json => { message => 'Not Found' }, status => 404 ) if !$after || $head ne 'main';
            $c->render( json => { ahead_by => scalar @$after, commits => [ map { { sha => "sha-$_", html_url => "https://test.test/commit/$_", commit => { message => "$_\n\nThe body." } } } @$after ] } );
        }
    );

    # MetaCPAN, under /metacpan: the versions in $state->{cpan} for each distribution.
    $r->get('/metacpan/release/versions/:dist')->to(
        cb => sub ($c) {
            my $dist = $c->param('dist');
            return $c->render( json => { message => 'Internal Server Error' }, status => 500 ) if $state->{cpan_fail}{$dist};
            $c->render( json => { releases => [ map { { version => $_ } } @{ $state->{cpan}{$dist} // [] } ] } );
        }
    );
    $r->get('/comment')->to( cb => sub ($c) { $c->render( json => { user => { login => $state->{commenter} } } ) } );
    return $app;
}

# The GraphQL search for the open pull requests of an author, $state->{page} of
# them a page, with the index of the next one as the cursor.
sub search_pulls ( $c, $state ) {
    my $vars = $c->req->json->{variables};
    my ($login) = $vars->{q} =~ m{author:(\S+)};
    return $c->render( json => { errors => [ { message => 'API rate limit exceeded' } ] } ) if $state->{upstream_fail}{$login};
    my @all   = @{ $state->{upstream}{$login} // [] };
    my $from  = $vars->{after} // 0;
    my $to    = List::Util::min( $from + ( $state->{page} // 100 ), scalar @all ) - 1;
    my $count = $state->{upstream_count}{$login} // scalar @all;
    return $c->render( json => { data => { search => { issueCount => $count, pageInfo => { hasNextPage => $to < $#all ? Mojo::JSON::true : Mojo::JSON::false, endCursor => $to + 1 }, nodes => [ @all[ $from .. $to ] ] } } } );
}

1;
