#!perl
use 5.040;
no autovivification;
use warnings FATAL => 'all';
use re '/aasx';
use Test2::V0;
use Test2::Plugin::NoWarnings;
use FindBin::libs;
use File::Temp ();
use Mojo::File ();
use Mojo::JSON ();
use IPC::Run   ();

use App::Clod();
use App::Clod::Claude();
use App::Clod::Deps();

my $here   = Mojo::File->new(__FILE__)->dirname->to_abs;
my $fake   = $here->child(qw{bin fake-claude})->to_string;
my $tmp    = File::Temp->newdir;
my $record = "$tmp/record";

sub recorded () { return split /\0/, Mojo::File->new($record)->slurp }

subtest command => sub {
    my $claude = App::Clod::Claude->new( bin => 'test-claude', model => 'test-model', allowed_tools => [ 'Read', 'Bash(git log:*)' ] );
    my $cmd    = $claude->command( add_dirs => [ '/bogus/a', '/bogus/b' ], schema => { type => 'object' }, permission_mode => 'default' );
    is(
        $cmd,
        [
            qw{test-claude -p --output-format stream-json --verbose --model test-model --permission-mode default},
            '--allowedTools', 'Read,Bash(git log:*),Bash(rtk git log:*)',
            qw{--add-dir /bogus/a --add-dir /bogus/b},
            '--json-schema', '{"type":"object"}',
        ],
        'the arguments follow the run, one list element each'
    );
    my $plain = App::Clod::Claude->new( bin => 'test-claude' )->command( tools => [] );
    ok( !( grep { $_ eq '--allowedTools' || $_ eq '--model' } @$plain ), 'no tools and no model add no flags' );
    is( ( grep { $_ eq 'acceptEdits' } @$plain )[0], 'acceptEdits', 'the permission mode defaults to acceptEdits' );

    # The rtk hook rewrites a command before the permission check.
    is(
        [ map { App::Clod::Claude::rtk_too($_) } 'Read', 'Bash(prove:*)', 'Bash(*/bin/provision *)', 'Bash(rtk git:*)' ],
        [ 'Read', 'Bash(prove:*)', 'Bash(rtk prove:*)', 'Bash(*/bin/provision *)', 'Bash(rtk */bin/provision *)', 'Bash(rtk git:*)' ],
        'each Bash rule also allows the command that rtk makes of it, and other rules stay as they are'
    );
    is(
        [ map { App::Clod::Claude::rtk_too($_) } 'Bash(cat:*)', 'Bash(tail -n:*)', 'Bash(catalog:*)' ],
        [ 'Bash(cat:*)', 'Bash(rtk read:*)', 'Bash(tail -n:*)', 'Bash(rtk read -n:*)', 'Bash(catalog:*)', 'Bash(rtk catalog:*)' ],
        'rtk reads a file for cat, head and tail, so their rules allow rtk read, and a longer name is no such command'
    );
    my $reads = App::Clod::Claude->new( bin => 'test-claude', allowed_tools => [ 'Bash(head:*)', 'Bash(tail:*)' ] )->command;
    is( $reads->[-1], 'Bash(head:*),Bash(rtk read:*),Bash(tail:*)', 'two rules that rtk reads alike give its rule once' );
};

# The hook of the settings of a run, run as claude runs it, on a request to
# edit $file.  What it printed.
sub skill_hook ( $cmd, $file ) {
    my ($at) = grep { $cmd->[$_] eq '--settings' } 0 .. $#$cmd;
    die "no --settings\n" if !defined $at;
    my $hooks   = Mojo::JSON::decode_json( $cmd->[ $at + 1 ] )->{hooks}{PermissionRequest};
    my $hook    = $hooks->[0]{hooks}[0];
    my $request = Mojo::JSON::encode_json( { tool_name => 'Edit', tool_input => { file_path => "$file" } } );
    my $out     = q{};
    IPC::Run::run( [ $hook->{command}, @{ $hook->{args} } ], '<', \$request, '>', \$out ) or die "the hook failed\n";
    return $out;
}

subtest 'command, and the skills of the work tree' => sub {
    my $tree  = Mojo::File->new("$tmp/skill-tree");
    my $skill = $tree->child(qw{.claude skills test SKILL.md});
    $skill->dirname->make_path;
    my $claude = App::Clod::Claude->new( bin => 'test-claude' );
    like( skill_hook( $claude->command( dir => "$tree" ), $skill ), qr/"behavior":"allow"/, 'a run that edits its work tree may edit a skill of it' );
    is( skill_hook( $claude->command( dir => "$tree" ), $tree->child(qw{.claude settings.json}) ), q{}, 'and nothing else of .claude' );
    ok( !( grep { $_ eq '--settings' } @{ $claude->command( dir => "$tree", permission_mode => 'default' ) } ), 'a run that may not edit gets no hook, which would let it' );

    my $lib = Mojo::File->new("$tmp/agent-lib");
    App::Clod::Deps::install_programs("$lib");
    my $from_lib = App::Clod::Claude->new( bin => 'test-claude', lib => "$lib" )->command( dir => "$tree" );
    like( skill_hook( $from_lib, $skill ), qr/"behavior":"allow"/, 'with an agent lib, the hook runs from its bin, which the agent account can read' );
};

subtest program_args => sub {
    my $lib = Mojo::File->new("$tmp/agent-lib");
    App::Clod::Deps::install_programs("$lib");
    my $quiet = Mojo::File->new("$tmp/no-job")->make_path;
    for my $case ( [ 'from share', App::Clod::Claude->new( bin => 'test-claude' ) ], [ 'from the bin of the agent lib', App::Clod::Claude->new( bin => 'test-claude', lib => "$lib" ) ] ) {
        my ( $how, $claude ) = @$case;
        my @args = $claude->program_args('clod-wait-leftovers');
        is( [ @args[ 0, 1 ] ], [ '-i', $^X ], "a program $how runs on the perl of the worker, with an empty environment" );
        my ( $out, $err ) = ( q{}, q{} );
        ok( IPC::Run::run( [ '/usr/bin/env', @args, 1, "$quiet" ], '<', \undef, '>', \$out, '2>', \$err ), "and runs $how with only core modules" ) or diag $err;
    }
    is( ( App::Clod::Claude->new( bin => 'test-claude', lib => "$lib" )->program_args('clod-wait-leftovers') )[2], "$lib/bin/clod-wait-leftovers", 'with an agent lib, the program is the copy in its bin' );
};

subtest run => sub {
    my $claude = App::Clod::Claude->new( bin => $fake, env => { FAKE_CLAUDE_RECORD => $record, FAKE_CLAUDE_STREAM => $here->child(qw{data stream-ok.jsonl})->to_string } );
    my @seen;
    my $outcome = $claude->run( dir => "$tmp", prompt => 'the prompt', on_event => sub ($e) { push @seen, $e->{type} } );

    is( $outcome->{ok},                                                 1,               'a clean exit with a good result is ok' ) or diag $outcome->{stderr};
    is( $outcome->{structured},                                         { answer => 4 }, 'the structured answer comes back' );
    is( $outcome->{cost},                                               0.25,            'and the cost' );
    is( $outcome->{usage}{output_tokens},                               381,             'and the usage' );
    is( $outcome->{session_id},                                         'test-session',  'and the session' );
    is( $outcome->{rate_limit}{unifiedWindows}{five_hour}{utilization}, 0.13,            'and the quota windows' );
    ok( !exists $outcome->{quota_reset}, 'an allowed quota sets no reset' );
    is( \@seen, [qw{system assistant rate_limit_event result}], 'each JSON line is an event, and other lines are not' );

    my ( $cwd, $prompt ) = recorded();
    is( $cwd,    "$tmp",       'it runs in the directory it was given' );
    is( $prompt, 'the prompt', 'with the prompt on standard input' );

    is( dies { $claude->run( dir => '/bogus/nowhere', prompt => 'x' ) }, "/bogus/nowhere is not a directory\n", 'a missing directory dies before anything runs' );
    like( dies { $claude->run( dir => "$tmp" ) }, qr/needs\ a\ prompt/, 'so does a missing prompt' );
};

subtest 'run, and the environment of claude' => sub {
    local $ENV{GH_TOKEN}                = 'test-github-token';
    local $ENV{GITHUB_TOKEN}            = 'test-github-token';
    local $ENV{CLAUDE_CODE_OAUTH_TOKEN} = 'test-claude-token';
    my $names  = "$tmp/env-names";
    my $claude = App::Clod::Claude->new( bin => $fake, env => { FAKE_CLAUDE_ENV => $names, FAKE_CLAUDE_STREAM => $here->child(qw{data stream-ok.jsonl})->to_string, TEST_EXTRA => 1 } );
    $claude->run( dir => "$tmp", prompt => 'x' );
    my %seen = map { $_ => 1 } split /\n/, Mojo::File->new($names)->slurp;
    ok( !$seen{GH_TOKEN} && !$seen{GITHUB_TOKEN}, 'claude, and every command it runs, gets no GitHub token' );
    ok( $seen{CLAUDE_CODE_OAUTH_TOKEN},           'but keeps its own token' );
    ok( $seen{TEST_EXTRA},                        'and the extra environment' );
    is( $ENV{GH_TOKEN}, 'test-github-token', 'and the worker keeps the GitHub token for itself' );
};

subtest 'run, as another account' => sub {
    local $ENV{PATH}                    = join q{:}, $here->child(qw{bin sudo-dir}), $here->child('bin'), $ENV{PATH};
    local $ENV{GH_TOKEN}                = 'test-github-token';
    local $ENV{CLAUDE_CODE_OAUTH_TOKEN} = 'test-claude-token';
    local $ENV{FAKE_SUDO_RECORD}        = "$tmp/sudo-account";
    my $names  = "$tmp/env-as-agent";
    my $claude = App::Clod::Claude->new(
        bin    => 'fake-claude',
        run_as => 'test-agent',
        env    => { FAKE_CLAUDE_ENV => $names, FAKE_CLAUDE_RECORD => $record, FAKE_CLAUDE_STREAM => $here->child(qw{data stream-ok.jsonl})->to_string, GH_TOKEN => 'test-github-token' },
    );
    my $outcome = $claude->run( dir => "$tmp", prompt => 'the prompt' );
    is( $outcome->{ok},                              1,            'a run through sudo finds claude on the PATH of the worker, which secure_path replaces' ) or diag $outcome->{stderr};
    is( Mojo::File->new("$tmp/sudo-account")->slurp, 'test-agent', 'and runs as the account of run_as' );
    my %seen = map { $_ => 1 } split /\n/, Mojo::File->new($names)->slurp;
    ok( !$seen{CLAUDE_CODE_OAUTH_TOKEN}, 'the token of the worker does not go through sudo, which would log it' );
    ok( $seen{FAKE_CLAUDE_STREAM},       'and the extra environment' );
    ok( !$seen{GH_TOKEN},                'but not the GitHub token, even when the extra environment names it' );
    my ( $cwd, $prompt ) = recorded();
    is( $cwd,    "$tmp",       'in the directory that it was given' );
    is( $prompt, 'the prompt', 'with the prompt on standard input' );
};

# In -p a call that the permissions do not allow is refused, and the result
# says which.
subtest 'run, with refused calls' => sub {
    my $stream = Mojo::File->new("$tmp/stream-denied.jsonl");
    my @denied = (
        { tool_name => 'Bash',     tool_use_id => 'a', tool_input => { command   => 'rtk git add -A', description => 'Stage' } },
        { tool_name => 'Write',    tool_use_id => 'b', tool_input => { file_path => '/bogus/.git/hooks/pre-commit' } },
        { tool_name => 'WebFetch', tool_use_id => 'c', tool_input => {} },
    );
    $stream->spew( Mojo::JSON::encode_json( { type => 'result', is_error => Mojo::JSON::false, result => 'done', structured_output => {}, total_cost_usd => 0.1, usage => {}, permission_denials => \@denied } ) . "\n" );
    my $outcome = App::Clod::Claude->new( bin => $fake, env => { FAKE_CLAUDE_STREAM => "$stream" } )->run( dir => "$tmp", prompt => 'x' );
    is( $outcome->{ok},     1,                                                                             'a run with refused calls can still end well' );
    is( $outcome->{denied}, [ 'Bash(rtk git add -A)', 'Write(/bogus/.git/hooks/pre-commit)', 'WebFetch' ], 'and it says each refused call, as the rule that would allow it' );

    my $clean = App::Clod::Claude->new( bin => $fake, env => { FAKE_CLAUDE_STREAM => $here->child(qw{data stream-ok.jsonl})->to_string } )->run( dir => "$tmp", prompt => 'x' );
    is( $clean->{denied}, [], 'a run with none refused says none' );
};

# A rule, a hook of the work tree and a check of claude itself each refuse a
# call, and the rule alone does not say which one did.  The tool result that
# the run got does.
subtest 'run, with the reason of each refused call' => sub {
    my $stream = Mojo::File->new("$tmp/stream-denied-why.jsonl");
    my $hook   = 'PreToolUse:Bash hook error: Before this commit, load test-skill with the Skill tool.';
    my @events = (
        { type => 'user', message => { content => [ { type => 'tool_result', tool_use_id => 'a', is_error => Mojo::JSON::true, content => "\n  $hook  \nmore of the hook" } ] } },
        { type => 'user', message => { content => 'a prompt, not a tool result' } },
        {
            type    => 'user',
            message => {
                content => [
                    { type => 'tool_result', tool_use_id => 'b', is_error => Mojo::JSON::true,  content => [ { type => 'text', text => q{A file redirect in this command can't be checked before it runs} } ] },
                    { type => 'tool_result', tool_use_id => 'c', is_error => Mojo::JSON::false, content => 'ok' },
                ]
            }
        },
        {
            type               => 'result',
            is_error           => Mojo::JSON::false,
            result             => 'done',
            structured_output  => {},
            total_cost_usd     => 0.1,
            usage              => {},
            permission_denials => [
                { tool_name => 'Bash',  tool_use_id => 'a', tool_input => { command   => 'git commit -m x' } },
                { tool_name => 'Bash',  tool_use_id => 'b', tool_input => { command   => "git commit -F - <<'EOF'\nx\nEOF" } },
                { tool_name => 'Write', tool_use_id => 'c', tool_input => { file_path => '/bogus' } },
            ],
        },
    );
    $stream->spew( join q{}, map { local ($_) = $_; Mojo::JSON::encode_json($_) . "\n" } @events );
    my $outcome = App::Clod::Claude->new( bin => $fake, env => { FAKE_CLAUDE_STREAM => "$stream" } )->run( dir => "$tmp", prompt => 'x' );
    is(
        $outcome->{denied},
        [ "Bash(git commit -m x) -- $hook", "Bash(git commit -F - <<'EOF'\nx\nEOF) -- A file redirect in this command can't be checked before it runs", 'Write(/bogus)' ],
        'each refused call says the first line of what the run was told, and a call with no error says nothing more'
    );
    ok( !exists $outcome->{errors}, 'and the errors of the run stay out of its outcome' );
};

# A hook refuses a call until the run loads a skill, and the same call then
# goes through.  The permissions did not stop it, so it is not denied.
subtest 'run, with a refused call that a later call got past' => sub {
    my $stream = Mojo::File->new("$tmp/stream-retried.jsonl");
    my $hook   = 'PreToolUse:Bash hook error: Before this commit, load test-skill with the Skill tool.';
    my $use    = sub ( $id, $tool,  %input ) { return { type => 'assistant', message => { content => [ { type => 'tool_use', id => $id, name => $tool, input => \%input } ] } } };
    my $answer = sub ( $id, $error, $text ) { return { type => 'user', message => { content => [ { type => 'tool_result', tool_use_id => $id, is_error => $error, content => $text } ] } } };
    my ( $yes, $no ) = ( Mojo::JSON::true, Mojo::JSON::false );
    my @events = (
        $use->( 'a', 'Bash', command => 'git commit -m x', description => 'Commit' ),
        $answer->( 'a', $yes, $hook ),
        $use->( 'b', 'Bash', description => 'Commit again', command => 'git commit -m x' ),
        $answer->( 'b', $no, 'ok' ),
        $use->( 'c', 'Write', file_path => '/bogus/a' ),
        $answer->( 'c', $yes, 'refused' ),
        $use->( 'd', 'Write', file_path => '/bogus/b' ),
        $answer->( 'd', $no, 'ok' ),
        $use->( 'e', 'Bash', command => 'prove -l' ),
        $answer->( 'e', $no, 'ok' ),
        $use->( 'f', 'Bash', command => 'prove -l' ),
        $answer->( 'f', $yes, 'refused' ),
        {
            type               => 'result',
            is_error           => $no,
            result             => 'done',
            structured_output  => {},
            total_cost_usd     => 0.1,
            usage              => {},
            permission_denials => [
                { tool_name => 'Bash',  tool_use_id => 'a', tool_input => { command   => 'git commit -m x', description => 'Commit' } },
                { tool_name => 'Write', tool_use_id => 'c', tool_input => { file_path => '/bogus/a' } },
                { tool_name => 'Bash',  tool_use_id => 'f', tool_input => { command   => 'prove -l' } },
            ],
        },
    );
    $stream->spew( join q{}, map { local ($_) = $_; Mojo::JSON::encode_json($_) . "\n" } @events );
    my $outcome = App::Clod::Claude->new( bin => $fake, env => { FAKE_CLAUDE_STREAM => "$stream" } )->run( dir => "$tmp", prompt => 'x' );
    is( $outcome->{retried}, ["Bash(git commit -m x) -- $hook"],                            'a refused call that the same call later got past is retried, whatever its description' );
    is( $outcome->{denied},  [ 'Write(/bogus/a) -- refused', 'Bash(prove -l) -- refused' ], 'a call with other input, or one that only got through before the refusal, stays denied' );
    ok( !( grep { exists $outcome->{$_} } qw{calls passed call_count} ), 'and the calls of the run stay out of its outcome' );
};

subtest call_key => sub {
    is( App::Clod::Claude::call_key( 'Bash', { command => 'x', timeout => 5 } ), App::Clod::Claude::call_key( 'Bash', { timeout => 5, command => 'x', description => 'y' } ), 'the order of the input and its description do not matter' );
    isnt( App::Clod::Claude::call_key( 'Bash', { command => 'x' } ), App::Clod::Claude::call_key( 'Bash', { command => 'x', timeout => 5 } ), 'every other field of the input does' );
    isnt( App::Clod::Claude::call_key( 'Read', { file_path => '/bogus' } ), App::Clod::Claude::call_key( 'Edit', { file_path => '/bogus' } ), 'and so does the tool' );
};

subtest 'run, with no newline after the last event' => sub {
    my $claude = App::Clod::Claude->new( bin => $fake, env => { FAKE_CLAUDE_STREAM => $here->child(qw{data stream-unterminated.jsonl})->to_string } );
    my @seen;
    my $outcome = $claude->run( dir => "$tmp", prompt => 'x', on_event => sub ($e) { push @seen, $e->{type} } );
    is( \@seen,                 [qw{system assistant rate_limit_event result}], 'the last event still counts' );
    is( $outcome->{structured}, { answer => 4 },                                'with its answer' );
    is( $outcome->{cost},       0.25,                                           'and its cost' );
};

subtest 'run, with no result' => sub {
    my $claude  = App::Clod::Claude->new( bin => $fake, env => { FAKE_CLAUDE_STREAM => $here->child(qw{data stream-no-result.jsonl})->to_string } );
    my $outcome = $claude->run( dir => "$tmp", prompt => 'x' );
    is( $outcome->{exit}, 0, 'a run that exits zero' );
    is( $outcome->{ok},   0, 'but sends no result is not ok' );
    like( $outcome->{stderr}, qr/\Aclaude\ ended\ without\ a\ result\./, 'and says why' );
};

subtest absorb => sub {
    my %outcome = ( events => 1 );
    foreach my $event ( { type => 'assistant', message => {} }, { type => 'test-type-from-a-later-claude' }, {}, { type => 'system', subtype => 'test-subtype', session_id => 'test-session' } ) {
        App::Clod::Claude::absorb( \%outcome, $event );
    }
    is( \%outcome, { events => 1 }, 'an event that it does not read leaves the outcome as it is' );
    App::Clod::Claude::absorb( \%outcome, { type => 'system', subtype => 'init', session_id => 'test-session' } );
    is( $outcome{session_id}, 'test-session', 'and the init event gives the session' );
};

subtest ends => sub {
    is( App::Clod::Claude::ends( 'abcdefghij',  5 ), 'abcdefghij',                            'text of twice the length is kept whole' );
    is( App::Clod::Claude::ends( 'abcdefghijk', 5 ), "abcde\n[1 characters left out]\nghijk", 'one character more keeps the first and the last five' );
    is( App::Clod::Claude::ends( q{},           5 ), q{},                                     'and nothing is nothing' );
};

subtest 'run, at the limit' => sub {
    my $claude  = App::Clod::Claude->new( bin => $fake, env => { FAKE_CLAUDE_STREAM => $here->child(qw{data stream-limited.jsonl})->to_string, FAKE_CLAUDE_EXIT => 1 } );
    my $outcome = $claude->run( dir => "$tmp", prompt => 'x' );
    is( $outcome->{ok},          0,          'a run at the limit is not ok' );
    is( $outcome->{exit},        1,          'and keeps its exit code' );
    is( $outcome->{quota_reset}, 1793233200, 'and reports when the quota resets' );
};

subtest 'run, with a refused token' => sub {
    my $claude  = App::Clod::Claude->new( bin => $fake, env => { FAKE_CLAUDE_STREAM => $here->child(qw{data stream-unauthorized.jsonl})->to_string, FAKE_CLAUDE_EXIT => 1 } );
    my $outcome = $claude->run( dir => "$tmp", prompt => 'x' );
    is( $outcome->{ok},           0, 'a run whose token the API refuses is not ok' );
    is( $outcome->{unauthorized}, 1, 'and says that the token was refused' );
    like( $outcome->{result}, qr/401\ Invalid\ bearer\ token/, 'with the reason' );
    ok( !exists $outcome->{quota_reset}, 'and is not taken for the quota' );

    my $limited = App::Clod::Claude->new( bin => $fake, env => { FAKE_CLAUDE_STREAM => $here->child(qw{data stream-limited.jsonl})->to_string, FAKE_CLAUDE_EXIT => 1 } )->run( dir => "$tmp", prompt => 'x' );
    ok( !$limited->{unauthorized}, 'an error that is not a 401 is not a refused token' );
};

subtest plugins => sub {

    # A claude that answers the two plugin commands as the real one does, and
    # records that the marketplaces were refreshed first.
    my $home = Mojo::File->new("$tmp/plugin-home");
    my $bin  = $home->child('claude');
    $home->child(qw{.claude plugins})->make_path;
    $bin->spew(<<~'SH');
        #!/bin/sh
        case "$*" in
          'plugin marketplace update') echo refreshed >> "$HOME/log" ;;
          'plugin list --json') grep -q refreshed "$HOME/log" || exit 3; cat "$HOME/installed.json" ;;
          'plugin uninstall --scope '*) echo "$PWD $*" >> "$HOME/uninstalled" ;;
          *) exit 2 ;;
        esac
        SH
    chmod 0755, "$bin" or die "chmod $bin: $!";
    my $market = $home->child('market');
    my $meta   = $market->child('.claude-plugin')->make_path;
    $meta->child('marketplace.json')->spew( Mojo::JSON::encode_json( { plugins => [ { name => 'kit', version => '0.14.0' }, { name => 'other', version => '9' } ] } ) );
    $home->child(qw{.claude plugins known_marketplaces.json})->spew( Mojo::JSON::encode_json( { 'test-market' => { installLocation => "$market" }, 'gone-market' => { installLocation => "$home/nowhere" } } ) );

    # One install for the account, and the installs that runs in two clones left.
    my $clone = $home->child('clone')->make_path->to_string;
    my $other = $home->child('other')->make_path->to_string;
    $home->child('installed.json')->spew(
        Mojo::JSON::encode_json(
            [
                { id => 'kit@test-market',  version => '0.12.0', scope => 'project', projectPath => $clone },
                { id => 'kit@test-market',  version => '0.13.0', scope => 'user' },
                { id => 'kit@test-market',  version => '0.12.0', scope => 'local', projectPath => $other },
                { id => 'lost@gone-market', version => '1.0' },
                { id => 'kit@test-market',  version => '0.12.0', scope => 'project', projectPath => "$home/gone" },
            ]
        )
    );

    local $ENV{HOME} = "$home";
    my $plugins = App::Clod::Claude->new( bin => "$bin" )->plugins;
    is(
        $plugins,
        [ { id => 'kit@test-market', version => '0.13.0', latest => '0.14.0', scope => 'user' }, { id => 'lost@gone-market', version => '1.0', latest => undef, scope => 'user' } ],
        'each plugin installed for the account, once, with the version that its marketplace offers and its scope, after a refresh, and not an install for a project'
    );

    my @forgot = App::Clod::Claude->new( bin => "$bin" )->forget_plugins( $clone, $other );
    is( \@forgot, [ 'kit@test-market', 'kit@test-market' ], 'forget_plugins uninstalls each install for a project in the directories that it is given' );
    is(
        [ split m{\n},                                                $home->child('uninstalled')->slurp ],
        [ "$clone plugin uninstall --scope project kit\@test-market", "$other plugin uninstall --scope local kit\@test-market" ],
        'in its scope, in the directory of the project, where claude finds it, and not for the account or a directory that it was not given'
    );
    is( [ App::Clod::Claude->new( bin => '/bogus/claude' )->forget_plugins() ], [], 'and with no directory, it asks claude nothing' );
    like( dies { App::Clod::Claude->new( bin => "$bin" )->cli(qw{no such}) }, qr/\A\S+\ no\ such:\ failed\n\z/, 'a command of claude that fails dies' );
};

subtest 'the agent lib' => sub {

    # A claude that prints what the agent lib gives each program it runs.
    my $bin = Mojo::File->new("$tmp/lib-claude");
    $bin->spew(qq{#!/bin/sh\nprintf '%s|%s' "\${PERL5LIB:-none}" "\${PATH%%:*}"\n});
    chmod 0755, "$bin" or die "chmod $bin: $!";
    local $ENV{PERL5LIB} = '/bogus/bot-lib/lib/perl5';

    is( App::Clod::Claude->new( bin => "$bin", lib => '/bogus/agent-lib' )->cli('x'), '/bogus/agent-lib/lib/perl5|/bogus/agent-lib/bin', 'claude gets the agent lib first on PERL5LIB and its bin first on PATH' );
    like( App::Clod::Claude->new( bin => "$bin" )->cli('x'), qr/\Anone\|/, 'and without one, no PERL5LIB, so not the modules of the bot' );

    local $ENV{PATH} = join q{:}, $here->child(qw{bin sudo-dir}), $ENV{PATH};
    is( App::Clod::Claude->new( bin => "$bin", lib => '/bogus/agent-lib', run_as => 'test-agent' )->cli('x'), '/bogus/agent-lib/lib/perl5|/bogus/agent-lib/bin', 'also as another account, through sudo, which resets the environment' );

    my $with = App::Clod::Claude->new( bin => 'test-claude', lib => '/bogus/agent-lib', allowed_tools => ['Bash(git:*)'] );
    is( $with->command->[-1],                               'Bash(git:*),Bash(rtk git:*),Read(//bogus/agent-lib/**)', 'a run may read the agent lib with the Read tool, by its absolute path' );
    is( $with->command( tools => [] )->[-1],                'Read(//bogus/agent-lib/**)',                             'also a run with no other tool' );
    is( ( grep { $_ eq '--add-dir' } @{ $with->command } ), 0,                                                        'and the lib is no directory of the session, which a run could also edit' );
};

subtest 'the own lib of the agent' => sub {

    # A claude that prints the lib path, the first two of PATH, and the own lib.
    my $bin = Mojo::File->new("$tmp/own-lib-claude");
    $bin->spew(qq{#!/bin/sh\nIFS=:; set -- \$PATH; printf '%s|%s:%s|%s' "\$PERL5LIB" "\$1" "\$2" "\${CLOD_OWN_LIB:-none}"\n});
    chmod 0755, "$bin" or die "chmod $bin: $!";
    my %libs   = ( lib => '/bogus/agent-lib', own_lib => '/bogus/own-lib' );
    my $wanted = '/bogus/agent-lib/lib/perl5:/bogus/own-lib/lib/perl5|/bogus/agent-lib/bin:/bogus/own-lib/bin|/bogus/own-lib';
    is( App::Clod::Claude->new( bin => "$bin", %libs )->cli('x'), $wanted, 'comes after the agent lib on PERL5LIB and PATH, so it cannot replace a tool, and CLOD_OWN_LIB names it' );

    local $ENV{PATH} = join q{:}, $here->child(qw{bin sudo-dir}), $ENV{PATH};
    is( App::Clod::Claude->new( bin => "$bin", %libs, run_as => 'test-agent' )->cli('x'), $wanted, 'also through sudo' );
};

subtest 'the lib of what the spoke needs' => sub {
    my $claude = App::Clod::Claude->new( lib => '/bogus/agent-lib', spoke_lib => '/bogus/harness-lib', own_lib => '/bogus/own-lib' );
    my %env    = $claude->run_env;
    is( $env{PERL5LIB},                           '/bogus/agent-lib/lib/perl5:/bogus/harness-lib/lib/perl5:/bogus/own-lib/lib/perl5', 'comes after the agent lib and before the own lib, so the agent can replace none of its modules' );
    is( [ ( split m{:}, $env{PATH} )[ 0 .. 2 ] ], [qw{/bogus/agent-lib/bin /bogus/harness-lib/bin /bogus/own-lib/bin}],               'and the same on PATH' );
};

subtest 'the perls of perlbrew' => sub {
    my $claude = App::Clod::Claude->new( perlbrew_root => '/bogus/perlbrew' );
    my %env    = $claude->run_env;
    is( $env{PERLBREW_ROOT}, '/bogus/perlbrew', 'PERLBREW_ROOT names the root, so that perlbrew list names its perls' );
    my @cmd   = @{ $claude->command( dir => '/bogus/dir', prompt => 'p', tools => ['Read'] ) };
    my ($at)  = grep { $cmd[$_] eq '--allowedTools' } 0 .. $#cmd;
    my %rules = map  { $_ => 1 } split m{,}, $cmd[ $at + 1 ];
    is( [ grep { $rules{$_} } 'Bash(perlbrew list)', 'Bash(/bogus/perlbrew/perls/*/bin/perl *)', 'Bash(/bogus/perlbrew/perls/*/bin/prove *)' ], [ 'Bash(perlbrew list)', 'Bash(/bogus/perlbrew/perls/*/bin/perl *)', 'Bash(/bogus/perlbrew/perls/*/bin/prove *)' ], 'and the run may list them, and run the perl and the prove of each' );
    is( [ grep { index( $_, 'perlbrew install' ) >= 0 } keys %rules ],                                                                          [],                                                                                                                 'and may not install one' );
    is( { App::Clod::Claude->new->run_env }->{PERLBREW_ROOT},                                                                                   undef,                                                                                                              'with no root, there is no PERLBREW_ROOT' );
};

subtest is_behind => sub {
    my %cases = (
        'a newer patch'                      => [ '0.13.0', '0.13.1', 1 ],
        'a two-part version, as dotted'      => [ '0.9',    '0.10',   1 ],
        'the same version'                   => [ '1.0',    '1.0',    0 ],
        'an older version offered'           => [ '2.0',    '1.9',    0 ],
        'no version offered'                 => [ '1.0',    undef,    0 ],
        'no version string, but a different' => [ 'beta',   'gamma',  1 ],
    );
    for my $what ( sort keys %cases ) {
        my ( $have, $offered, $behind ) = @{ $cases{$what} };
        is( App::Clod::Claude::is_behind( { version => $have, latest => $offered } ), $behind, $what );
    }
};

subtest 'run, with a TMPDIR' => sub {

    # A claude that writes the TMPDIR that it got, and then answers as the fake.
    my $seen = "$tmp/tmpdir-seen";
    my $bin  = Mojo::File->new("$tmp/tmpdir-claude");
    $bin->spew(qq{#!/bin/sh\nprintf '%s' "\$TMPDIR" > '$seen'\nexec '$fake' "\$@"\n});
    chmod 0755, "$bin" or die "chmod $bin: $!";
    local $ENV{TMPDIR} = '/bogus/worker-tmp';
    my %env = ( FAKE_CLAUDE_STREAM => $here->child(qw{data stream-ok.jsonl})->to_string );

    my $outcome = App::Clod::Claude->new( bin => "$bin", env => \%env )->run( dir => "$tmp", prompt => 'x', tmpdir => '/bogus/run-scratch' );
    is( $outcome->{ok},                1,                    'a run with a tmpdir is ok' ) or diag $outcome->{stderr};
    is( Mojo::File->new($seen)->slurp, '/bogus/run-scratch', 'and claude gets it as its TMPDIR, in place of the TMPDIR of the worker' );

    local $ENV{PATH} = join q{:}, $here->child(qw{bin sudo-dir}), $ENV{PATH};
    unlink $seen;
    $outcome = App::Clod::Claude->new( bin => "$bin", env => \%env, run_as => 'test-agent' )->run( dir => "$tmp", prompt => 'x', tmpdir => '/bogus/agent-scratch' );
    is( $outcome->{ok},                1,                      'also as another account' ) or diag $outcome->{stderr};
    is( Mojo::File->new($seen)->slurp, '/bogus/agent-scratch', 'through sudo, which resets the environment' );

    unlink $seen;
    App::Clod::Claude->new( bin => "$bin", env => \%env )->run( dir => "$tmp", prompt => 'x' );
    is( Mojo::File->new($seen)->slurp, '/bogus/worker-tmp', 'a run with no tmpdir keeps the TMPDIR of the worker' );
};

subtest as_account_in => sub {

    # A program that prints where it runs and its argument, and fails on request.
    my $bin = Mojo::File->new("$tmp/where");
    $bin->spew(qq{#!/bin/sh\n[ "\$1" = fail ] && { echo 'it went wrong' >&2; exit 3; }\nprintf '%s|%s' "\$(pwd)" "\$1"\n});
    chmod 0755, "$bin" or die "chmod $bin: $!";
    my $dir = Mojo::File->new("$tmp/in-here")->make_path->realpath;

    my $claude = App::Clod::Claude->new( bin => 'test-claude' );
    is( $claude->as_account_in( "$dir", 60, "$bin", 'an-argument' ), "$dir|an-argument", 'the program runs in the directory, with its arguments, and its output comes back' );
    like( dies { $claude->as_account_in( "$dir", 60, "$bin", 'fail' ) }, qr/\A\Q$bin\E\ fail:\ it\ went\ wrong$/m, 'a program that fails dies with what it printed on its standard error' );

    my $slow = Mojo::File->new("$tmp/slow-cleanup");
    $slow->spew("#!/bin/sh\nsleep 5\n");
    chmod 0755, "$slow" or die "chmod $slow: $!";
    like( dies { $claude->as_account_in( "$dir", 1, "$slow" ) }, qr/timeout/i, 'a program past its seconds is stopped, and dies' );

    local $ENV{PATH}             = join q{:}, $here->child(qw{bin sudo-dir}), $ENV{PATH};
    local $ENV{FAKE_SUDO_RECORD} = "$tmp/sudo-in";
    is( App::Clod::Claude->new( bin => 'test-claude', run_as => 'test-agent' )->as_account_in( "$dir", 60, "$bin", 'x' ), "$dir|x",     'as another account it runs in the directory too' );
    is( Mojo::File->new("$tmp/sudo-in")->slurp,                                                                           'test-agent', 'through sudo, as the account of run_as' );
};

subtest as_account_output => sub {

    # A program that prints on both of its outputs, and fails on request.
    my $bin = Mojo::File->new("$tmp/both-outputs");
    $bin->spew(qq{#!/bin/sh\necho out; echo err >&2; echo "in \$(pwd)"\n[ "\$1" = fail ] && exit 3\nexit 0\n});
    chmod 0755, "$bin" or die "chmod $bin: $!";
    my $dir    = Mojo::File->new("$tmp/output-here")->make_path->realpath;
    my $claude = App::Clod::Claude->new( bin => 'test-claude' );
    is( $claude->as_account_output( "$dir", 60, "$bin" ), { ok => 1, output => "out\nerr\nin $dir\n", timed_out => 0 }, 'a program that passes is ok, and both of its outputs come back in order, from the directory' );
    is( $claude->as_account_output( "$dir", 60, "$bin", 'fail' ), { ok => 0, output => "out\nerr\nin $dir\n", timed_out => 0 }, 'a program that fails does not die, and is not ok' );

    my $slow = Mojo::File->new("$tmp/slow-output");
    $slow->spew("#!/bin/sh\necho started\nsleep 5\n");
    chmod 0755, "$slow" or die "chmod $slow: $!";
    like( $claude->as_account_output( "$dir", 1, "$slow" ), { ok => 0, timed_out => 1 }, 'a program past its seconds is stopped, and says so' );

    local $ENV{PATH}             = join q{:}, $here->child(qw{bin sudo-dir}), $ENV{PATH};
    local $ENV{FAKE_SUDO_RECORD} = "$tmp/sudo-output";
    is( App::Clod::Claude->new( bin => 'test-claude', run_as => 'test-agent' )->as_account_output( "$dir", 60, "$bin" )->{ok}, 1,            'as another account it runs too' );
    is( Mojo::File->new("$tmp/sudo-output")->slurp,                                                                            'test-agent', 'through sudo, as the account of run_as' );
};

subtest 'run, past the timeout' => sub {
    my $slow = "$tmp/slow";
    Mojo::File->new($slow)->spew("#!/bin/sh\nsleep 5\n");
    chmod 0755, $slow or die "chmod $slow: $!";
    my $outcome = App::Clod::Claude->new( bin => $slow, timeout => 1 )->run( dir => "$tmp", prompt => 'x' );
    is( $outcome->{timed_out}, 1, 'a run past the timeout is killed and says so' );
    is( $outcome->{ok},        0, 'and is not ok' );
};

done_testing;
