package App::Clod::Claude;

# ABSTRACT: Run claude -p in a directory and read what it did

use 5.040;
no autovivification;
use warnings FATAL => 'all';
use re '/aasx';
use Mojo::Base -base, -signatures;

use IPC::Run   ();
use List::Util ();
use Mojo::File ();
use Mojo::JSON();
use Time::HiRes qw{time};
use version     ();

# How long to wait when a run hit the limit and did not say when it resets.
my $UNKNOWN_RESET = 1800;

# How much of each end of its stderr a run keeps in the job result.
my $STDERR_END = 2000;

# The PermissionRequest hook of a run that edits, in share/agent-bin.
my $SKILL_HOOK = 'clod-skill-edits';

=head1 WHAT CLAUDE DOES NOT GET

C<@WITHHELD> names the variables of the worker that a C<claude> run, and every
command that it runs, does not get.  By default they are C<GH_TOKEN> and
C<GITHUB_TOKEN>, the token of the bot.  A spoke run commits, and the job pushes
the branch and opens the pull request with the token itself.  With the token in
its environment, an agent that may run C<git> or C<perl> could push, or call
the API, wherever the bot can.  C<CLAUDE_CODE_OAUTH_TOKEN> stays, because
claude needs it, unless L</run_as> is set.  C<run> takes them out after it adds L</env>, so C<env> cannot
give them back.

That keeps the token out of the environment of claude, but not out of its
reach, while claude runs as the account of the worker.  A process can read
F</proc/$pid/environ> of every process of its own account, and the worker has
the token in its environment.  So set L</run_as> on a host where an agent runs
unattended.

=cut

our @WITHHELD = qw{GH_TOKEN GITHUB_TOKEN};

=head1 THE SKILLS OF A WORK TREE

Claude Code protects F<.claude/>.  In C<acceptEdits> it asks before it writes
there, and no allow rule answers for a person.  In C<-p> nobody answers, so a
run cannot change a skill of its repository.  So a run in C<acceptEdits>,
which is how a run that changes a work tree runs, gets
L</skill_settings>: a C<PermissionRequest> hook, F<clod-skill-edits> of
F<share/agent-bin>, that allows an C<Edit> or C<Write> inside
F<.claude/skills/> of its C<dir>, and decides nothing else.  The change still
reaches the default branch only through a pull request.  A run in another
mode does not get the hook, because there the hook would let a run that may
not edit edit the skills.

The hook runs from the F<bin> of L</lib>, where L<App::Clod::Deps/install_programs>
puts it for the account of L</run_as> to read and run, or from F<share> with
no L</lib>.  It runs on the perl of the worker, C<$^X>, with an empty
environment.  So C<PERL5LIB>, which names L</own_lib>, a lib that the agent
may install into, cannot give it another module, and C<PATH> cannot give it
another perl.

=cut

=attr bin

The C<claude> program.

=cut

has bin => 'claude';

=attr model

The C<--model>, or undef for the default.

=cut

has model => undef;

=attr timeout

Seconds before the run is killed.

=cut

has timeout => 3600;

=attr env

Extra environment for the child, such as the OpenTelemetry variables.

=cut

has env => sub { {} };

=attr allowed_tools

The default C<--allowedTools>.

=cut

has allowed_tools => sub { [] };

=attr run_as

The account that claude runs as, through C<sudo>, or undef to run it as the
worker.  The account cannot read F</proc/$pid/environ> of the worker, so it
cannot reach the token.  sudo needs a rule such as:

    worker ALL=(agent) NOPASSWD:SETENV: ALL

C<SETENV> is for C<--preserve-env>, which passes the names in L</env> through
the environment.  The argument list is no place for them, because C<ps> shows
it to every account.

The account brings its own C<CLAUDE_CODE_OAUTH_TOKEN>, for example from a file
that only it can read, through a L</bin> that loads it and runs claude.  The
token of the worker does not go through sudo, because sudo logs each variable
that C<--preserve-env> passes, with its value, to the journal.  C<PATH> goes to
F</usr/bin/env> as an argument instead, because the C<secure_path> of sudo
replaces it otherwise, and the git hooks of a spoke find their tools on it.
C<-H> makes the C<HOME> of the account the C<HOME> of claude, so its settings
are the settings of that account.

The account and the worker share the workspace through a group.  See
L<App::Clod::Spoke/DESCRIPTION>.

=cut

has run_as => undef;

=attr lib

A local lib, such as C<agent_lib> of F<clod.conf>, that comes first on the
C<PERL5LIB> of every program that claude runs, with its F<bin> first on
C<PATH>.  It holds the tools of the agent.  Default none: then claude gets the
C<PATH> of the worker, and no C<PERL5LIB>, so not the modules of the bot.

Every run may read it with the Read tool, through a C<Read> rule beside its
tools, so that a run can read the source and the POD of the policies and the
tools that it is held to.  The lib is not a directory of the session, which a
run in C<acceptEdits> could also edit.

=cut

has lib => undef;

=attr spoke_lib

A local lib that holds what the spoke of the run needs to build and to run,
such as C<harness_lib> of F<clod.conf>, which the worker fills and the agent
cannot write.  It comes after L</lib> on C<PERL5LIB> and C<PATH>, so that it
cannot replace a tool of the agent, and before L</own_lib>, so that a module
that the agent installs cannot replace one of it.  Default none.

=cut

has spoke_lib => undef;

=attr own_lib

A local lib that the agent may install into, such as C<agent_own_lib> of
F<clod.conf>.  It comes after L</lib> and L</spoke_lib> on C<PERL5LIB>, with
its F<bin> after theirs on C<PATH>, so that it adds modules and cannot replace
one of theirs.  C<CLOD_OWN_LIB> names it, for F<clod-cpm>.  Default none.

=cut

has own_lib => undef;

=attr perlbrew_root

A perlbrew root that holds the perl of the floor of the spoke of the run,
which the worker builds and the agent cannot write, as
L<App::Clod::Tasks/prepare_floor_perl> says.  With one, claude runs with it as
C<PERLBREW_ROOT>, so that C<perlbrew list> names its perls, and the run may
run C<perlbrew list>, and the F<perl> and the F<prove> of each perl of the
root, by their absolute paths.  The run gets no rule for another command of
perlbrew, so it cannot install a perl.  Default none.

=cut

has perlbrew_root => undef;

=method run_env

The C<PATH> and C<PERL5LIB> that claude runs with, as a hash, from L</lib>,
L</spoke_lib> and L</own_lib>, in that order, C<CLOD_OWN_LIB> with an
L</own_lib>, and C<PERLBREW_ROOT> with a L</perlbrew_root>.

Returns Str, each name and value of the hash in turn, in list context.

    my %env = $claude->run_env;

=cut

sub run_env ($self) {
    my @libs = grep { defined } $self->lib, $self->spoke_lib, $self->own_lib;
    my %env  = ( PATH => join q{:}, ( map { "$_/bin" } @libs ), $ENV{PATH} // () );
    $env{PERL5LIB}      = join q{:}, map { "$_/lib/perl5" } @libs if @libs;
    $env{CLOD_OWN_LIB}  = $self->own_lib       if defined $self->own_lib;
    $env{PERLBREW_ROOT} = $self->perlbrew_root if defined $self->perlbrew_root;
    return %env;
}

=method command

The argument list, for C<%run> as C<run> takes it.  Separate so that a test can
read it.

Returns ArrayRef[Str], the program and its arguments.

    my $cmd = $claude->command( dir => $dir, prompt => $prompt );

=cut

sub command ( $self, %run ) {
    my @tmp = defined $run{tmpdir} ? ( '/usr/bin/env', "TMPDIR=$run{tmpdir}" ) : ();
    my @cmd = $self->as_account( @tmp, $self->bin, qw{-p --output-format stream-json --verbose} );
    push @cmd, '--model', $self->model if $self->model;
    my $mode = $run{permission_mode} // 'acceptEdits';
    push @cmd, '--permission-mode', $mode;
    push @cmd, '--settings',        $self->skill_settings( $run{dir} ) if $mode eq 'acceptEdits' && defined $run{dir};
    my $root  = $self->perlbrew_root;
    my @perls = defined $root ? ( 'Bash(perlbrew list)', map { "Bash($root/perls/*/bin/$_ *)" } qw{perl prove} ) : ();
    my $tools = [ @{ $run{tools} // $self->allowed_tools }, ( defined $self->lib ? 'Read(/' . $self->lib . '/**)' : () ), @perls ];
    push @cmd, '--allowedTools',         join( q{,}, List::Util::uniq( map { rtk_too($_) } @$tools ) ) if @$tools;
    push @cmd, '--add-dir',              $_ for @{ $run{add_dirs} // [] };
    push @cmd, '--json-schema',          Mojo::JSON::encode_json( $run{schema} ) if $run{schema};
    push @cmd, '--append-system-prompt', $run{system}                            if $run{system};
    return \@cmd;
}

=method skill_settings

C<($dir)>.  The C<--settings> of a run in the work tree C<$dir>, as JSON: a
C<PermissionRequest> hook, F<clod-skill-edits>, that lets the run edit the
skills of C<$dir>.  See L</THE SKILLS OF A WORK TREE>.

Returns Str, the settings as JSON.

    my $json = $claude->skill_settings($dir);

=cut

sub skill_settings ( $self, $dir ) {
    my $run = { type => 'command', command => '/usr/bin/env', args => [ $self->program_args($SKILL_HOOK), Mojo::File->new($dir)->to_abs->to_string ] };
    return Mojo::JSON::encode_json( { hooks => { PermissionRequest => [ { matcher => 'Edit|Write', hooks => [$run] } ] } } );
}

=method program_args

C<($name)>.  The arguments to F</usr/bin/env> that run the perl program
C<$name> of F<share/agent-bin> as L</THE SKILLS OF A WORK TREE> describes:
from the F<bin> of L</lib>, or from F<share> with no L</lib>, on C<$^X>, with
an empty environment.

Returns Str, each argument, in list context.

    my @cmd = ( '/usr/bin/env', $claude->program_args('clod-wait-leftovers'), 60, $dir );

=cut

sub program_args ( $self, $name ) {
    my $program = defined $self->lib ? Mojo::File->new( $self->lib, 'bin', $name ) : App::Clod::share_dir()->child( 'agent-bin', $name );
    return ( '-i', $^X, "$program" );
}

=method child_env

The environment that claude runs with: C<%ENV>, the C<env> of claude, and,
when there is no L</run_as>, the C<PATH> and C<PERL5LIB> of L</run_env>, and no
other C<PERL5LIB>.  None of C<@WITHHELD>.  With an account, L</as_account>
passes C<PATH> and C<PERL5LIB> to F</usr/bin/env> instead, because sudo resets
the environment.

Returns Str, each name and value of the environment in turn, in list context.

    local %ENV = $claude->child_env;

=cut

sub child_env ($self) {
    my %env = ( %ENV, %{ $self->env } );
    delete @env{@WITHHELD};
    if ( !$self->run_as ) {
        delete $env{PERL5LIB};
        %env = ( %env, $self->run_env );
    }
    return %env;
}

=method as_account

C<(@cmd)>.  The argument list that runs C<@cmd> as L</run_as>, through sudo as
L</run_as> describes, or C<@cmd> itself when there is no such account.

Returns Str, each word of the argument list, in list context.

    my @cmd = $claude->as_account(qw{git status});

=cut

sub as_account ( $self, @cmd ) {
    my $account = $self->run_as // return @cmd;
    my @kept    = sort { $a cmp $b } grep { $_ ne 'CLAUDE_CODE_OAUTH_TOKEN' } keys %{ $self->env };
    my %env     = $self->run_env;
    return ( qw{sudo -n -H -u}, $account, ( @kept ? '--preserve-env=' . join( q{,}, @kept ) : () ), qw{-- /usr/bin/env}, ( map { "$_=$env{$_}" } sort keys %env ), @cmd );
}

=method cli

C<(@args)>.  Runs C<claude @args> as L</as_account> does, for a command of
claude that is not a session, such as C<plugin list>, and returns what it
printed.  Dies with what it printed on its standard error if it fails.

Returns Str, the standard output of claude.

    my $json = $claude->cli(qw{plugin list --json});

=cut

sub cli ( $self, @args ) { return $self->as_account_run( $self->bin, @args ) }

=method as_account_run

C<(@cmd)>.  Runs C<@cmd> as L</as_account> does, with the C<env> of claude and
none of C<@WITHHELD>, and returns what it printed.  Dies with what it printed
on its standard error if it fails.

Returns Str, the standard output of C<@cmd>.

    my $out = $claude->as_account_run(qw{git status});

=cut

sub as_account_run ( $self, @cmd ) { return $self->as_account_in( q{.}, 600, @cmd ) }

=method as_account_in

C<($dir, $seconds, @cmd)>.  Runs C<@cmd> in the directory C<$dir> as
L</as_account_run> does, and stops it after C<$seconds>.  Returns what it
printed, and dies with what it printed on its standard error if it fails.

Returns Str, the standard output of C<@cmd>.

    my $out = $claude->as_account_in( $dir, 60, qw{git status} );

=cut

sub as_account_in ( $self, $dir, $seconds, @cmd ) {
    my ( $out, $err ) = ( q{}, q{} );
    my $ok = $self->in_account( $dir, $seconds, \@cmd, '>', \$out, '2>', \$err );
    die "@cmd: " . ( $err ne q{} ? $err : $@ || 'failed' ) . "\n" if !$ok;
    return $out;
}

=method as_account_output

C<($dir, $seconds, @cmd)>.  Runs C<@cmd> in C<$dir> as L</as_account_in>
does, and stops it after C<$seconds>.  It does not die when C<@cmd> fails.
It is for a command whose failure is a result, such as a test run.

Returns HashRef: C<ok>, true when C<@cmd> exited zero, C<output>, what it
printed on its standard output and its standard error, in the order that it
printed them, and C<timed_out>, true when it was stopped after C<$seconds>.

    my $ran = $claude->as_account_output( $dir, 600, qw{prove -lr t} );

=cut

sub as_account_output ( $self, $dir, $seconds, @cmd ) {
    my $out = q{};
    my $ok  = $self->in_account( $dir, $seconds, \@cmd, '>&', \$out );
    my $why = $ok ? q{} : $@;
    return { ok => $ok ? 1 : 0, output => $out, timed_out => index( lc $why, 'timeout' ) >= 0 ? 1 : 0 };
}

=method in_account

C<($dir, $seconds, \@cmd, @redirects)>.  Runs C<@cmd> in C<$dir> as
L</as_account> does, with the environment of L</child_env>, no standard
input, and C<@redirects> for its output, as L<IPC::Run/run> takes them.  It
stops the command after C<$seconds>.  L</as_account_in> and
L</as_account_output> share it.

Returns Bool: true when the command exited zero.  When it is false, C<$@>
holds the error of L<IPC::Run>, such as a timeout, or is empty when the
command only exited nonzero.

    my $ok = $claude->in_account( $dir, 60, [qw{git status}], '>', \$out );

=cut

sub in_account ( $self, $dir, $seconds, $cmd, @redirects ) {
    local %ENV = $self->child_env;
    return eval {
        IPC::Run::run( [ $self->as_account(@$cmd) ], init => sub { chdir $dir or die "chdir $dir: $!\n" }, '<', \undef, @redirects, IPC::Run::timeout($seconds) );
    };
}

=method plugins

The plugins that claude has installed for its account, each a hash with
C<id>, such as C<perl-slop@troglodyne-marketplace>, C<version>, the version
that is installed, C<latest>, the version that its marketplace offers, or
undef when the marketplace does not say, and C<scope>, such as C<user>.  It
first refreshes the marketplaces, as C<claude plugin marketplace update> does.
The list of installed plugins does not say which version is the newest, and
the manifest of each marketplace does.

An install for one project, of the scope C<project> or C<local>, is left out,
because it applies only in that directory, and its record outlives the
directory.  Each plugin comes once.  An install that names no scope, from an
older Claude Code, has the scope C<user>.

Returns ArrayRef[HashRef], the plugins, sorted by C<id>.

    my @behind = grep { App::Clod::Claude::is_behind($_) } @{ $claude->plugins };

=cut

our %PROJECT_SCOPES = map { $_ => 1 } qw{project local};

sub plugins ($self) {
    $self->cli(qw{plugin marketplace update});
    my $installed = $self->installed;
    my $known     = Mojo::JSON::decode_json( $self->as_account_run( qw{/bin/sh -c}, 'cat "$HOME/.claude/plugins/known_marketplaces.json"' ) );
    my %offered;
    for my $market ( sort keys %$known ) {
        my $dir      = $known->{$market}{installLocation}                                                                         // next;
        my $manifest = eval { Mojo::JSON::decode_json( $self->as_account_run( 'cat', "$dir/.claude-plugin/marketplace.json" ) ) } // next;
        $offered{"$_->{name}\@$market"} = $_->{version} for grep { ref $_ eq 'HASH' && defined $_->{name} } @{ $manifest->{plugins} // [] };
    }
    my %seen;
    my @account = grep { !$seen{ $_->{id} }++ } sort { $a->{id} cmp $b->{id} } grep { !$PROJECT_SCOPES{ $_->{scope} // q{} } } @$installed;
    return [ map { { id => $_->{id}, version => $_->{version}, latest => $offered{ $_->{id} }, scope => $_->{scope} // 'user' } } @account ];
}

=method installed

What C<claude plugin list --json> prints, decoded: each install of a plugin,
of every scope, with C<id>, C<version>, C<scope> and, for an install for one
project, C<projectPath>.

Returns ArrayRef[HashRef], the installs.

    my $installs = $claude->installed;

=cut

sub installed ($self) { return Mojo::JSON::decode_json( $self->cli(qw{plugin list --json}) ) }

=method forget_plugins

C<(@dirs)>, absolute paths.  Uninstalls each plugin that Claude Code
installed for the project in one of C<@dirs>, with
C<claude plugin uninstall --scope>, in that directory.  The uninstall finds
the install by the directory that it runs in, and the record stays after the
directory is gone.  Dies when an uninstall fails.

Returns Str, each id that it uninstalled, in list context.  It returns an
empty list when it uninstalled nothing.

    my @gone = $claude->forget_plugins($dir);

=cut

our $UNINSTALL_SECONDS = 60;

sub forget_plugins ( $self, @dirs ) {
    return if !@dirs;
    my %dir  = map  { $_ => 1 } @dirs;
    my @here = grep { $PROJECT_SCOPES{ $_->{scope} // q{} } && $dir{ $_->{projectPath} // q{} } } @{ $self->installed };
    for my $plugin (@here) {
        $self->as_account_in( $plugin->{projectPath}, $UNINSTALL_SECONDS, $self->bin, qw{plugin uninstall --scope}, @{$plugin}{qw{scope id}} );
    }
    return map { $_->{id} } @here;
}

=func is_behind

C<($plugin)>, an entry of L</plugins>.  True when its marketplace offers a
newer version than the one that is installed.  The versions compare as
versions, so 0.10 is newer than 0.9.  A version that is no version string is
behind when it differs from the one offered.

Returns Bool, true when the plugin is behind.

    say $plugin->{id} if App::Clod::Claude::is_behind($plugin);

=cut

sub is_behind ($plugin) {
    my ( $have, $offered ) = @$plugin{qw{version latest}};
    return 0 if !defined $offered || !defined $have;
    my $newer = eval { version->declare($offered) > version->declare($have) };
    return defined $newer ? ( $newer ? 1 : 0 ) : ( $offered ne $have ? 1 : 0 );
}

=func rtk_too

C<($rule)>.  The permission rule, and for a rule of the C<Bash> tool the same
rule for the command that rtk makes of it.  The rtk hook rewrites C<git add -A>
to C<rtk git add -A> before the permission check, so C<Bash(git:*)> alone does
not allow it, and a run with no person to ask is refused.  A rule for rtk
itself comes back alone.  rtk names a few commands otherwise, as
C<%RTK_NAMES> lists them: it rewrites C<tail -20 FILE> to C<rtk read FILE
--tail-lines 20>, so C<Bash(tail:*)> also gives C<Bash(rtk read:*)>.

Returns Str, each rule, in list context.

    my @rules = App::Clod::Claude::rtk_too('Bash(git:*)');

=cut

our %RTK_NAMES = map { $_ => 'read' } qw{cat head tail};

sub rtk_too ($rule) {
    my ( $word, $rest ) = $rule =~ m/\ABash[(] ([^\s:)]+) (.*) [)]\z/;
    return $rule if !defined $word || $word eq 'rtk';
    return ( $rule, 'Bash(rtk ' . ( $RTK_NAMES{$word} // $word ) . "$rest)" );
}

=method run

Takes C<dir>, C<prompt>, and optionally C<tools>, C<add_dirs>, C<schema>,
C<system>, C<permission_mode>, C<tmpdir> and C<on_event>.  C<tmpdir> is the
C<TMPDIR> of claude and of each program that it runs, so that a temporary file
goes where the run is cleaned up.  Returns a hash:

=over

=item ok

True when the process exited zero, and sent a result that was not an error.

=item result, structured

The final text, and the C<--json-schema> answer.

=item cost, usage, turns, session_id

=item rate_limit

The last C<rate_limit_info>: the utilization and reset time of each quota
window.

=item quota_reset

The epoch second when the quota opens again, set when a run hit the limit.

=item denied

Each tool call that claude refused, as L</denial> gives it, with the reason
that claude gave the run.  In C<-p> nobody can approve a call that the
permissions do not allow, so a refused call did not happen.  A refused call
that a later call got past is in C<retried> instead.

=item retried

Each tool call that claude refused, in the same form as C<denied>, where a
later call of the same tool with the same input succeeded.  The permissions
did not stop it.  Something changed between the two calls: a hook wanted a
skill loaded first, or the run met a race or a fault of the host.

=item unauthorized

True when the API refused the token with a 401.

=item stderr

What claude wrote to stderr.  Past 4000 characters, only the first 2000 and
the last 2000 are kept, so that both the start of a stack trace and the last
error survive.  See L</ends>.  When claude exited with no result, it starts
with C<claude ended without a result.>

=item exit, timed_out, events

=back

Returns HashRef, the outcome, with the keys above.

Dies when C<dir> or C<prompt> is missing, or when C<dir> is not a directory.

    my $outcome = $claude->run( dir => $dir, prompt => 'Fix the failing test.' );

=cut

sub run ( $self, %run ) {
    my $dir = $run{dir} // die "run needs a dir\n";
    die "$dir is not a directory\n" if !-d $dir;
    my $prompt = $run{prompt} // die "run needs a prompt\n";
    my $cmd    = $self->command(%run);

    my %outcome = ( events => 0 );
    my $buffer  = q{};
    my $stderr  = q{};
    my $take    = sub ($line) {
        my $event = eval { Mojo::JSON::decode_json($line) };
        return if ref $event ne 'HASH';
        $outcome{events}++;
        absorb( \%outcome, $event );
        $run{on_event}->($event) if $run{on_event};
    };
    my $read = sub ($chunk) {
        $buffer .= $chunk;
        while ( ( my $at = index $buffer, "\n" ) >= 0 ) { $take->( substr $buffer, 0, $at + 1, q{} ) }
    };

    local %ENV = $self->child_env;
    my $ok = eval {
        IPC::Run::run( $cmd, init => sub { chdir $dir or die "chdir $dir: $!\n" }, '<', \$prompt, '>', $read, '2>', \$stderr, IPC::Run::timeout( $self->timeout ) );
        1;
    };

    # The last event, when claude ended without its newline.
    $take->($buffer) if $buffer ne q{};
    $outcome{timed_out} = 1 if !$ok && index( lc $@, q{timeout} ) >= 0;
    $outcome{exit}      = $ok ? $? >> 8 : -1;
    $outcome{stderr}    = ends( $stderr, $STDERR_END );
    $outcome{stderr}    = "claude ended without a result. $outcome{stderr}" if $ok && !exists $outcome{result};
    $outcome{ok}        = $ok && !$outcome{exit} && !$outcome{is_error} && exists $outcome{result} ? 1 : 0;
    return \%outcome;
}

=func ends

C<($text, $length)>.  Returns C<$text> if it holds no more than twice
C<$length> characters.  Otherwise returns its first and its last C<$length>
characters, with a line between them that says how many were left out.

Returns Str, the text, or its two ends.

    my $short = App::Clod::Claude::ends( $stderr, 2000 );

=cut

sub ends ( $text, $length ) {
    my $over = length($text) - 2 * $length;
    return $text if $over <= 0;
    return substr( $text, 0, $length ) . "\n[$over characters left out]\n" . substr( $text, -$length );
}

my %ABSORB = (
    rate_limit_event => sub ( $outcome, $event ) {
        my $info = $event->{rate_limit_info} // {};
        $outcome->{rate_limit}  = $info;
        $outcome->{quota_reset} = $info->{resetsAt} if ( $info->{status} // 'allowed' ) ne 'allowed';
    },
    system => sub ( $outcome, $event ) {
        $outcome->{session_id} = $event->{session_id} if ( $event->{subtype} // q{} ) eq 'init';
    },
    assistant => sub ( $outcome, $event ) {
        my $content = ( $event->{message} // {} )->{content};
        return if ref $content ne 'ARRAY';
        for my $use ( grep { ref $_ eq 'HASH' && ( $_->{type} // q{} ) eq 'tool_use' && defined $_->{id} } @$content ) {
            $outcome->{calls}{ $use->{id} } = { order => ++$outcome->{call_count}, key => call_key( @{$use}{qw{name input}} ) };
        }
    },
    user => sub ( $outcome, $event ) {
        my $content = ( $event->{message} // {} )->{content};
        return if ref $content ne 'ARRAY';
        for my $result ( grep { ref $_ eq 'HASH' && defined $_->{tool_use_id} } @$content ) {
            if ( $result->{is_error} ) {
                $outcome->{errors}{ $result->{tool_use_id} } = first_line( $result->{content} );
            }
            elsif ( my $call = ( $outcome->{calls} // {} )->{ $result->{tool_use_id} } ) {
                $outcome->{passed}{ $call->{key} } = $call->{order};
            }
        }
    },
    result => sub ( $outcome, $event ) {
        $outcome->{result}       = $event->{result};
        $outcome->{structured}   = $event->{structured_output};
        $outcome->{cost}         = $event->{total_cost_usd} // 0;
        $outcome->{is_error}     = $event->{is_error} ? 1 : 0;
        $outcome->{unauthorized} = 1 if $outcome->{is_error} && ( $event->{api_error_status} // 0 ) == 401;
        $outcome->{turns}        = $event->{num_turns};
        my $errors = delete $outcome->{errors} // {};
        my $calls  = delete $outcome->{calls}  // {};
        my $passed = delete $outcome->{passed} // {};
        delete $outcome->{call_count};
        $outcome->{$_} = [] for qw{denied retried};

        for my $refused ( @{ $event->{permission_denials} // [] } ) {
            my $id       = $refused->{tool_use_id} // q{};
            my $after    = $passed->{ call_key( @{$refused}{qw{tool_name tool_input}} ) };
            my $got_past = defined $after && $after > ( ( $calls->{$id} // {} )->{order} // 0 );
            push @{ $outcome->{ $got_past ? 'retried' : 'denied' } }, denial( $refused, $errors->{$id} );
        }
        my $usage = $event->{usage} // {};
        $outcome->{usage} = { map { $_ => $usage->{$_} // 0 } qw{input_tokens output_tokens cache_read_input_tokens cache_creation_input_tokens} };
        $outcome->{quota_reset} //= time + $UNKNOWN_RESET
          if $outcome->{is_error} && ( $event->{result} // q{} ) =~ m{usage\ limit | out\ of\ extra\ usage | rate\ limit}i;
    },
);

=func denial

C<(\%denial, $why)>.  One entry of C<permission_denials> of a result, as the
permission rule that would have allowed it, such as C<Bash(git add -A)>: the
tool, and its command or the file that it wanted.  With C<$why>, the reason
that claude gave the run follows, after C< -- >.

The reason says which part of claude refused the call, and the rule alone
cannot.  For a list of commands that no rule allows all of, claude 2.1 names
the part: "The following part requires approval".  A hook of the work tree
refuses with C<PreToolUse:Bash hook error> and what the hook wants first, such
as a skill, and the run can do that and make the call again.  A check of
claude itself refuses some commands that a rule allows, such as one fed by a
heredoc: "A file redirect in this command can't be checked before it runs".

Returns Str, the rule, and the reason when there is one.

    my $line = App::Clod::Claude::denial( { tool_name => 'Bash', tool_input => { command => 'git push' } }, $why );

=cut

sub denial ( $denial, $why = undef ) {
    my $input = $denial->{tool_input} // {};
    my $what  = $input->{command}     // $input->{file_path} // $input->{path};
    my $tool  = $denial->{tool_name}  // 'a tool';
    my $call  = defined $what ? "$tool($what)" : $tool;
    return defined $why ? "$call -- $why" : $call;
}

=func call_key

C<($tool, \%input)>.  A string that is the same for two calls of C<$tool> with
the same input, whatever the order of its keys.  It leaves out the
C<description> of the input, which claude writes anew for each call and which
does not change what the call does.

Returns Str, the key.

    my $key = App::Clod::Claude::call_key( 'Bash', { command => 'git status' } );

=cut

sub call_key ( $tool, $input ) {
    my %input = %{ $input // {} };
    delete $input{description};
    return ( $tool // q{} ) . "\0" . Mojo::JSON::encode_json( \%input );
}

=func result_text

C<($content)>.  The text of the content of a tool result.  The content is a
string, or a list of parts, each with its text in C<text>, which come back
one to a line.  An empty string when there is no content.

Returns Str, the text.

    my $text = App::Clod::Claude::result_text( [ { type => 'text', text => 'All tests pass.' } ] );

=cut

sub result_text ($content) {
    return ref $content eq 'ARRAY' ? join( "\n", map { $_->{text} // q{} } grep { ref $_ eq 'HASH' } @$content ) : $content // q{};
}

=func first_line

C<($content)>.  The first line of the L</result_text> of a tool result that is
not blank, without the space around it, or undef when there is none.

Returns Str or undef: the line, or undef when every line is blank.

    my $reason = App::Clod::Claude::first_line( $result->{content} );

=cut

sub first_line ($content) {
    my ($line) = result_text($content) =~ m/^ \h* (\S [^\n]*?) \s* $/m;
    return $line;
}

=func absorb

C<(\%outcome, \%event)>.  Folds one stream-json event into the outcome that
C<run> returns.

It reads five types of event: C<rate_limit_event>, C<system> with the subtype
C<init>, C<assistant>, C<user> and C<result>.  Of C<assistant>, it reads only
each tool call, as L</call_key> gives it, in order.  Of C<user>, it reads each
tool result.  It keeps the first line of an error, as the reason of
L</denial>, and the last call of each key that succeeded.  When the result
comes, it sorts the refused calls into C<denied> and C<retried>, and drops
what it kept, so none of it is in the outcome.  Every other event leaves the outcome as it is, which includes
any type that a later claude adds.  C<on_event> still gets every event.

Returns nothing.

    App::Clod::Claude::absorb( \%outcome, $event );

=cut

sub absorb ( $outcome, $event ) {
    my $absorb = defined $event->{type} ? $ABSORB{ $event->{type} } : undef;
    $absorb->( $outcome, $event ) if $absorb;
    return;
}

1;

=head1 SYNOPSIS

    use 5.040;
    use App::Clod::Claude;

    my ( $worktree, $prompt ) = @ARGV;
    my $claude  = App::Clod::Claude->new( timeout => 1800 );
    my $outcome = $claude->run(
        dir      => $worktree,
        prompt   => $prompt,
        schema   => { type => 'object', required => ['summary'], properties => { summary => { type => 'string' } } },
        on_event => sub ($event) { print "$event->{type}\n" },
    );
    die $outcome->{stderr} if !$outcome->{ok};
    my $answer = $outcome->{structured};

=head1 DESCRIPTION

Runs C<claude -p> with C<--output-format stream-json>, with the prompt on
standard input and the working directory set to C<dir>.  So the CLAUDE.md, the
settings and the hooks of that directory apply to the run.  C<IPC::Run> runs it
from a list, never through a shell.

=cut
