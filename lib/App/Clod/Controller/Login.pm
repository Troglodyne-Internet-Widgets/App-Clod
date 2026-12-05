package App::Clod::Controller::Login;

# ABSTRACT: The login with GitHub, and the logout

use 5.040;
no autovivification;
use warnings FATAL => 'all';
use re '/aasx';
use Mojo::Base 'Mojolicious::Controller', -signatures;

use List::Util  ();
use Mojo::URL   ();
use Mojo::Util  ();
use Time::HiRes ();

use App::Clod::Tasks();

my $LOGIN_RE  = qr{\A [\w.-]+ \z};
my $AVATAR_RE = qr{\A https://avatars[.]githubusercontent[.]com/}i;

# Renders the login page, with the lists that decide who may come in.
my sub login_page ( $self, $status, $notice = undef ) {
    my $config = $self->clod_config;
    my @owners = @{ $config->{owners} };

    # An owner whose type GitHub does not say is cached as undef, so the next page asks again.
    my $known = $self->app->owner_types;
    my %type;
    for my $owner (@owners) {
        $type{$owner} = $known->{ fc $owner } //= eval { App::Clod::Tasks::github($config)->account_type($owner) };
        $self->log->warn( "GitHub did not say what kind of account $owner is: " . ( split m{\n}, $@ )[0] ) if !defined $type{$owner};
    }
    my @orgs   = grep { ( $type{$_} // q{} ) eq 'Organization' } @owners;
    my @either = grep { !defined $type{$_} } @owners;
    my %seen;
    my @users = grep { !$seen{ fc $_ }++ } @{ $config->{authorized_users} }, grep { ( $type{$_} // q{} ) eq 'User' } @owners;
    return $self->render( template => 'login', status => $status, notice => $notice, users => \@users, orgs => \@orgs, either => \@either );
}

=method page

F<GET /login>.  The login page: a button that goes to GitHub, and who may come
in.  A login in C<authorized_users> may, and so may a user of C<owners>, and a
member of an organization of C<owners>.  The page names each organization, and
the users when there are any.  It asks GitHub once for each process what kind
of account each owner is.  An owner that GitHub does not name gets a sentence
that fits either kind.

Returns Bool, what L<Mojolicious::Controller/render> returns.

    $app->routes->get('/login')->to('login#page');

=cut

sub page ($self) { return login_page( $self, 200 ) }

=method start

F<GET /login/github>.  Makes a random C<state>, which only this session knows,
and sends the person to the authorize page of GitHub with it, with the
C<client_id> and a C<redirect_uri> of F</login/github/callback> on the host
that the request came to.  It asks for no scope, so GitHub shares the public
profile only.

Returns Bool, what L<Mojolicious::Controller/redirect_to> returns.

    $app->routes->get('/login/github')->to('login#start');

=cut

sub start ($self) {
    my $config = $self->clod_config;
    my $state  = Mojo::Util::generate_secret();
    $self->session->{state} = $state;
    my $host = $self->req->url->to_abs;
    my $url  = Mojo::URL->new( $config->{github_web} . '/login/oauth/authorize' );
    $url->query(
        client_id    => $config->{github_oauth}{client_id},
        state        => $state,
        redirect_uri => 'https://' . $host->host_port . '/login/github/callback',
    );
    return $self->redirect_to($url);
}

=method callback

F<GET /login/github/callback>.  Checks the C<state> against the session, and
forgets it, so it serves once.  A missing or wrong C<state> gets a 400 page.
Then it trades the C<code> for the token of the person, and asks for the login
and the C<avatar_url>.  A login in C<authorized_users> may come in, and so may
a login that is an account of C<owners>, with no regard to case, as GitHub
compares logins.  Else a member of an organization of C<owners> may, which
GitHub tells the bot.  Anyone else gets a 403 page that names their login.
GitHub that does not answer gets a 502 page.

The session then holds C<login>, C<avatar_url> and C<logged_in_at>.  It never
holds the token of the person, which is dropped after these two calls.  Each
login goes through here again after C<session_max_age>, so that a person who
left the organization loses access.

Returns Bool, what L<Mojolicious::Controller/render> or
L<Mojolicious::Controller/redirect_to> returns.

    $app->routes->get('/login/github/callback')->to('login#callback');

=cut

sub callback ($self) {
    my $config   = $self->clod_config;
    my $expected = delete $self->session->{state} // q{};
    my $got      = $self->param('state')          // q{};
    my $code     = $self->param('code')           // q{};
    return login_page( $self, 400, 'The login did not start here, or it took too long, so it is not trusted.  Try again.' ) if $expected eq q{} || !Mojo::Util::secure_compare( $got, $expected );
    return login_page( $self, 400, 'GitHub sent no code, so nobody logged in.  Try again.' )                                if $code eq q{};

    my ( $user, $login, $member );
    my $asked = eval {
        my $gh = App::Clod::Tasks::github($config);
        my ( $web, $oauth ) = @$config{qw{github_web github_oauth}};
        $user  = $gh->user( $gh->exchange_code( $web, $oauth, $code ) );
        $login = $user->{login} // q{};
        die "GitHub gave no usable login\n" if $login !~ $LOGIN_RE;
        $member = App::Clod::Tasks::authorized( $config, $login );

        # Users and organizations share one namespace, so only the user that
        # an owner names can have its login.
        $member ||= List::Util::any { fc $_ eq fc $login } @{ $config->{owners} };
        for my $org ( @{ $config->{owners} } ) {
            last if $member;
            $member = $gh->org_member( $org, $login );
        }
        1;
    };
    if ( !$asked ) {
        $self->log->error( 'The login with GitHub failed: ' . ( split m{\n}, $@ )[0] );
        return login_page( $self, 502, 'GitHub did not answer the login.  Try again in a moment.' );
    }
    return login_page( $self, 403, "$login may not log in here, because that login is neither in the list of users nor a member of an organization below." ) if !$member;

    my $avatar = $user->{avatar_url} // q{};
    $self->session( login => $login, avatar_url => $avatar =~ $AVATAR_RE ? $avatar : q{}, logged_in_at => Time::HiRes::time() );
    return $self->redirect_to('/');
}

=method logout

F<POST /logout>.  Ends the session and shows the login page.  The route needs the
header C<X-Clod-Action>, as the buttons of F</act> do.  It is a POST so that
an image on another site cannot log a person out.

Returns Bool, what L<Mojolicious::Controller/render> returns.

    $app->routes->post('/logout')->to('login#logout');

=cut

sub logout ($self) {
    $self->session( expires => 1 );
    return login_page( $self, 200 );
}

1;

=head1 SYNOPSIS

    # Routes that App::Clod::startup makes when github_oauth is set:
    $app->routes->get('/login')->to('login#page');
    $app->routes->get('/login/github')->to('login#start');
    $app->routes->get('/login/github/callback')->to('login#callback');

=head1 DESCRIPTION

The login with GitHub of a person to the health page.  It is an OAuth App
flow.  See L<App::Clod::Config/github_oauth> for what the OAuth App needs, and
for who may log in.

The avatar loads from C<avatars.githubusercontent.com>, so a Content Security
Policy for the page, which it has none of now, must allow that host in
C<img-src>.

=cut
