package App::Clod::Tasks;

# ABSTRACT: The Minion tasks: inbox, triage, the spokes, and the scans

use 5.040;
no autovivification;
use warnings FATAL => 'all';
use re '/aasx';

use IPC::Run         ();
use List::Util       ();
use Mojo::File       ();
use Mojo::JSON       ();
use Mojo::Util       ();
use POSIX            ();
use Text::ParseWords ();
use Time::HiRes      qw{time};
use YAML::XS         ();

use App::Clod::Assets();
use App::Clod::Budget();
use App::Clod::Claude();
use App::Clod::CodeOwners();
use App::Clod::Config();
use App::Clod::Deps();
use App::Clod::Evidence();
use App::Clod::GitHub();
use App::Clod::Harness();
use App::Clod::Jobs();
use App::Clod::Loccount();
use App::Clod::MetaCPAN();
use App::Clod::Outage();
use App::Clod::Packages();
use App::Clod::Spoke();
use App::Clod::Triage();

use Config::INI::Reader();
use Dist::Conformance::Check::SystemPackages();
use JSON::Validator::Schema::Draft7();

# What each kind of notification asks the bot to do.
our %KIND = (
    assign           => 'fix',
    review_requested => 'review',
    author           => 'address_review',
    mention          => 'reply',
);

our %TASKS = (
    inbox_poll         => \&inbox_poll,
    triage             => \&triage,
    spoke_fix          => \&spoke_fix,
    spoke_review       => \&spoke_review,
    spoke_address      => \&spoke_address,
    sort_review        => \&sort_review,
    reply              => \&reply,
    report             => \&report,
    kickback           => \&kickback,
    harness_scan       => \&harness_scan,
    assigned_sweep     => \&assigned_sweep,
    activity_sweep     => \&activity_sweep,
    spoke_sweep        => \&spoke_sweep,
    upstream_sweep     => \&upstream_sweep,
    release_sweep      => \&release_sweep,
    loc_sweep          => \&loc_sweep,
    refresh_references => \&refresh_references,
    create_repo        => \&create_repo,
    file_issues        => \&file_issues,
    harness_fix        => \&harness_fix,
    self_check         => \&self_check,
    self_update        => \&self_update,
    assets_fetch       => \&assets_fetch,
    packages_install   => \&packages_install,
    packages_restore   => \&packages_restore,
);

# Each Minion schedule: its cron line and its task.
our %SCHEDULES = (
    inbox    => [ '* * * * *',    'inbox_poll' ],
    harness  => [ '17 * * * *',   'harness_scan' ],
    assigned => [ '*/15 * * * *', 'assigned_sweep' ],
    activity => [ '*/15 * * * *', 'activity_sweep' ],
    spokes   => [ '*/15 * * * *', 'spoke_sweep' ],
    upstream => [ '*/15 * * * *', 'upstream_sweep' ],
    releases => [ '47 * * * *',   'release_sweep' ],
    loc      => [ '53 * * * *',   'loc_sweep' ],
    self     => [ '7,37 * * * *', 'self_check' ],
);
our %SCHEDULED = map { $_->[1] => 1 } values %SCHEDULES;

# The tasks that run claude in a worktree of one spoke.
our %SPOKE_TASKS = map { $_ => 1 } qw{spoke_fix spoke_review spoke_address};

# The tasks whose runs write the instructions of a spoke run.  Their
# transcripts stay when they finish, beside the spoke job that may fail.
our %INSTRUCTING_TASKS = map { $_ => 1 } qw{triage sort_review};

my $HOUR          = 3600;
my $DAY           = 86_400;
my $CLAIM_SECONDS = 30 * $DAY;

# How long the evidence of a job stays after its last run.
our $EVIDENCE_SECONDS = 30 * $DAY;
my $WORK_LOCK_SECONDS = 4 * $HOUR;
my $HISTORY           = 10;

=func register

C<($app, $config)>.  Adds every task in C<%TASKS> to the Minion of the app.

    App::Clod::Tasks::register( $app, $config );

=cut

sub register ( $app, $config ) {
    for my $name ( sort keys %TASKS ) {
        my $code = $TASKS{$name};
        $app->minion->add_task( $name => sub ( $job, @args ) { return perform( $job, $config, $code, @args ) } );
    }
    return;
}

=func perform

C<($job, $config, $code, @args)>.  Runs the task, unless an outage holds it.
If GitHub refuses the token, it starts a GitHub outage, and the job waits
through C<hold> in place of failing.  When the task returns and the job
L</turned_out_fine>, it discards the transcripts that the claude runs of this
attempt wrote, as L</run_claude> says, unless C<keep_evidence> of the
configuration is true.

Returns Bool: 1 when the task returned, else what L</hold> returns.  Dies
with the error of the task when the task dies for any reason but a token that
GitHub refused.

    my $ok = App::Clod::Tasks::perform( $job, $config, \&App::Clod::Tasks::triage, $item );

=cut

sub perform ( $job, $config, $code, @args ) {
    return hold($job) if App::Clod::Outage::holding( $job->minion, $job->task );
    my $ok    = eval { $code->( $job, $config, @args ); 1 };
    my $error = $@;
    evidence( $job, $config )->discard if $ok && turned_out_fine($job) && !$config->{keep_evidence};
    return 1                           if $ok;
    die $error                         if !App::Clod::GitHub::is_unauthorized($error);
    App::Clod::Outage::begin( $job, github => $error );
    log_note( $job, 'GitHub refused the token; all work waits' );
    return hold($job);
}

=func evidence

C<($job, $config)>.  The L<App::Clod::Evidence> of this attempt of the job.

Returns an App::Clod::Evidence object.

    my $evidence = App::Clod::Tasks::evidence( $job, $config );

=cut

sub evidence ( $job, $config ) {
    return App::Clod::Evidence->new( root => $config->{evidence}, job => $job->id, attempt => $job->retries );
}

=func turned_out_fine

C<($job)>, after its task returned.  True when nothing about the job needs
the transcripts of its runs, so L</perform> discards them.  That is a job that
finished, or that the worker will finish because its task returned without a
result, with nothing in C<blocked> or C<error> of its result.  A job of
C<%INSTRUCTING_TASKS> never turned out fine here, because a spoke job that it
started can fail later, and its instructions came from this run.
L<App::Clod::Evidence/prune> removes those after C<$EVIDENCE_SECONDS>.

A job that failed, or that will retry, did not turn out fine, and a task
that died never gets here.

Returns Bool, 1 when the job turned out fine, else 0.

    my $fine = App::Clod::Tasks::turned_out_fine($job);

=cut

sub turned_out_fine ($job) {
    return 0 if $INSTRUCTING_TASKS{ $job->task };
    my $info = $job->info;
    return 0 if $info->{state} ne 'finished' && $info->{state} ne 'active';
    my $result = ref $info->{result} eq 'HASH' ? $info->{result} : {};
    return 0 if ( $result->{blocked} // q{} ) =~ m{\S} || defined $result->{error};
    return 1;
}

=func telemetry_attributes

C<($job, \%otel)>.  C<OTEL_RESOURCE_ATTRIBUTES> for the claude runs of the
job: the C<OTEL_RESOURCE_ATTRIBUTES> of C<%otel>, the C<otel> section of the
configuration, then C<clod.job_id>, C<clod.task>, C<clod.attempt>, and
C<clod.repo> and C<clod.origin> from the notes of the job when it has them.
Each value is percent-encoded, because the variable takes the W3C Baggage
format, where a comma, an equals sign or a space would end the value.

Returns Str, the value for C<OTEL_RESOURCE_ATTRIBUTES>.

    my $attributes = App::Clod::Tasks::telemetry_attributes( $job, $config->{otel} );

=cut

sub telemetry_attributes ( $job, $otel ) {
    my $notes = $job->info->{notes} // {};
    my %attr  = ( 'clod.job_id' => $job->id, 'clod.task' => $job->task, 'clod.attempt' => $job->retries, map { ( "clod.$_" => $notes->{$_} ) } grep { defined $notes->{$_} } qw{repo origin} );
    my $own   = $otel->{OTEL_RESOURCE_ATTRIBUTES} // q{};
    return join q{,}, ( $own ne q{} ? $own : () ), map { local ($_) = $_; "$_=" . Mojo::Util::url_escape( $attr{$_}, '^A-Za-z0-9\-._~/#' ) } sort keys %attr;
}

=func hold

C<($job)>.  Keeps the job from doing anything during an outage.  A scheduled
task finishes with the result of the last one and C<held>, because the schedule
starts the next one anyway.  Any other job retries after the outage lock
expires.

Returns Bool, what C<finish> of L<Minion::Job> returns, for a scheduled task.
Returns nothing for any other task, because it retries the job.

    return App::Clod::Tasks::hold($job) if $held;

=cut

sub hold ($job) {
    my ( $minion, $task ) = ( $job->minion, $job->task );
    return retry_after( $job, $App::Clod::Outage::SECONDS ) if !$SCHEDULED{$task};
    prune_history( $minion, $task );
    return $job->finish( { %{ last_result( $minion, $task ) // {} }, held => 1 } );
}

=func schedule

C<($minion)>.  Creates or updates the Minion schedules of C<inbox_poll>,
C<harness_scan>, C<assigned_sweep>, C<activity_sweep>, C<spoke_sweep>,
C<upstream_sweep>, C<release_sweep>, C<loc_sweep> and C<self_check>.

    App::Clod::Tasks::schedule( $app->minion );

=cut

sub schedule ($minion) {
    foreach my $name ( sort keys %SCHEDULES ) { $minion->schedule( $name => @{ $SCHEDULES{$name} } ) }
    return;
}

=func github

C<($config)>.  An L<App::Clod::GitHub> for that configuration.

Returns an App::Clod::GitHub object.

    my $gh = App::Clod::Tasks::github($config);

=cut

sub github ($config) { return App::Clod::GitHub->new( api => $config->{github_api}, timeout => $config->{http_timeout} ) }

=func spoke

C<($config, $repo)>.  An L<App::Clod::Spoke> for that repository.  With
C<run_as>, its C<as_agent> is L<App::Clod::Claude/as_account> of L</claude>, so
that the clone of a claude run belongs to the account that claude runs as.

Returns an App::Clod::Spoke object.

    my $spoke = App::Clod::Tasks::spoke( $config, 'Owner/Name' );

=cut

sub spoke ( $config, $repo ) {
    my $claude = claude($config);
    return App::Clod::Spoke->new(
        repo         => $repo,
        workspace    => $config->{workspace},
        github_web   => $config->{github_web},
        author_name  => $config->{bot},
        author_email => $config->{bot_email},
        ( $claude->run_as ? ( as_agent => sub (@cmd) { $claude->as_account(@cmd) } ) : () ),
    );
}

=func claude

C<($config)>.  An L<App::Clod::Claude> with the configured program, tools and
telemetry.  Its default tools are C<allowed_tools> and then C<extra_tools>.
The runs that change a repository get them, and the rules of
L</change_tools> after them, which include what the repositories of the run
declare in F<clod.json>.  A read-only run passes
C<read_tools> as C<tools>, so C<extra_tools> never reaches it.

Returns an App::Clod::Claude object.

    my $claude = App::Clod::Tasks::claude($config);

=cut

sub claude ($config) {
    my $c   = $config->{claude};
    my %env = %{ $config->{otel} };
    $env{CLAUDE_CODE_ENABLE_TELEMETRY} = 1 if %env;
    return App::Clod::Claude->new(
        bin           => $c->{bin},
        model         => $c->{model},
        run_as        => $c->{run_as},
        lib           => $config->{agent_lib},
        own_lib       => $config->{agent_own_lib},
        timeout       => $c->{timeout},
        allowed_tools => [ @{ $c->{allowed_tools} }, @{ $c->{extra_tools} } ],
        env           => \%env,
    );
}

=func prompt

Reads F<share/prompts/$name.md> and fills its C<{{name}}> placeholders.

Returns Str, the text of the prompt with each placeholder filled.  A
placeholder with no value in C<%vars> becomes the empty string.

    my $text = App::Clod::Tasks::prompt( 'fix', repo => 'Owner/Name', branch => 'clod/1-title' );

=cut

sub prompt ( $name, %vars ) {
    my $text = App::Clod::share_dir()->child( 'prompts', "$name.md" )->slurp('UTF-8');
    $text =~ s/\{\{(\w+)\}\}/$vars{$1} \/\/ q{}/ge;
    return $text;
}

=func last_result

C<($minion, $task)>.  The result of the newest finished job of that task, or
undef.

Returns HashRef or undef: the result of the job, or undef when no job of the
task finished.  Each task that this module schedules finishes with a hash.

    my $cursor = App::Clod::Tasks::last_result( $minion, 'inbox_poll' ) // {};

=cut

sub last_result ( $minion, $task ) {
    my $info = App::Clod::Jobs::list( $minion, { tasks => [$task], states => ['finished'], limit => 1 } )->[0];
    return $info ? $info->{result} : undef;
}

=func prune_history

Removes all but the last few finished jobs, and the last few failed jobs, of a
scheduled task.

    App::Clod::Tasks::prune_history( $minion, 'harness_scan' );

=cut

# The scheduled tasks run all day; only their last results mean anything.
sub prune_history ( $minion, $task, $keep = $HISTORY ) {
    for my $state (qw{finished failed}) {
        my $jobs = $minion->jobs( { tasks => [$task], states => [$state] } );
        next if $jobs->total <= $keep;
        my $seen = 0;
        while ( my $info = $jobs->next ) {
            $minion->job( $info->{id} )->remove if ++$seen > $keep;
        }
    }
    return;
}

=func log_note

Appends to the job's C<log> note and to the application log.

    App::Clod::Tasks::log_note( $job, 'opened the pull request' );

=cut

sub log_note ( $job, $message ) {
    my $log = $job->info->{notes}{log} // [];
    push @$log, { at => time, message => $message };
    $job->note( log => $log );
    $job->app->log->info( sprintf 'job %d (%s): %s', $job->id, $job->task, $message );
    return;
}

=func system_text

C<($config, $task)>.  The text that the claude runs of the task append to
their system prompt: F<share/prompts/commands.md>, which every run gets,
because every run is held to the rules of its tools; C<spoke_prompt> for a
spoke task, and with an C<agent_own_lib> F<share/prompts/install.md>, which
says how to install a module; then the C<system_prompts> text of the task.
A blank line goes between them.

Returns Str, the parts joined by blank lines.

    my $system = App::Clod::Tasks::system_text( $config, 'spoke_fix' );

=cut

sub system_text ( $config, $task ) {
    my @spoke = $SPOKE_TASKS{$task} ? ( $config->{spoke_prompt}, $config->{agent_own_lib} ? prompt('install') : undef ) : ();
    return join "\n\n", grep { ( $_ // q{} ) ne q{} } prompt('commands'), @spoke, $config->{system_prompts}{$task};
}

=func packages_prompt

C<($config, @programs)>.  What a run that changes a spoke is told about a
system package that the host lacks: F<share/prompts/system-packages.md>.
With C<@programs>, from L</declared_programs>, it also names the programs
that the run may run, as L</programs_prompt> does.  Empty
without C<system_packages>, because then the hub installs nothing.

Returns Str, the text for the prompt, or the empty string without
C<system_packages>.

    my $text = App::Clod::Tasks::packages_prompt( $config, 'ffmpeg' );

=cut

sub packages_prompt ( $config, @programs ) {
    return q{} if !$config->{system_packages};
    return prompt( 'system-packages', programs => programs_prompt(@programs) );
}

=func programs_prompt

C<(@programs)>.  What a run is told about the programs of L</declared_programs>
that it may run: F<share/prompts/package-programs.md>.

Returns Str, the text for the prompt, or the empty string without
C<@programs>.

    my $text = App::Clod::Tasks::programs_prompt('ffmpeg');

=cut

sub programs_prompt (@programs) {
    return @programs ? prompt( 'package-programs', programs => join q{, }, map { "`$_`" } @programs ) : q{};
}

=func change_tools

C<($config, \@rules, @programs)>.  The tools of a run that changes a spoke:
the default tools of L</claude>, then C<@rules>, from L</declared_rules>, and
then the rule C<Bash(PROGRAM:*)> for each of C<@programs>, from
L</declared_programs>.

Returns ArrayRef[Str], the rules of the tools, in that order.

    my $tools = App::Clod::Tasks::change_tools( $config, \@rules, 'ffmpeg' );

=cut

sub change_tools ( $config, $rules, @programs ) {
    return [ @{ claude($config)->allowed_tools }, @$rules, map { "Bash($_:*)" } @programs ];
}

=func test_tools

C<($config, \@rules, @programs)>.  The tools of a run that reads a branch and
runs its tests, but changes nothing: C<read_tools> and C<test_tools> of the
C<claude> configuration, then the rules and the programs, as
L</change_tools> adds them.  It has no C<extra_tools>, which are for the runs
that change a repository.

Returns ArrayRef of Str, the tools.

    my $tools = App::Clod::Tasks::test_tools( $config, [ declared_rules( $job, $gh, $checkouts ) ], @programs );

=cut

sub test_tools ( $config, $rules, @programs ) {
    return [ @{ $config->{claude}{read_tools} }, @{ $config->{claude}{test_tools} }, @$rules, map { "Bash($_:*)" } @programs ];
}

=func retry_after

C<($job, $delay)>.  Retries the job in C<$delay> seconds, and returns nothing,
which is how L</run_claude> tells its callers that the job will retry.

    return App::Clod::Tasks::retry_after( $job, 120 ) if !$guard;

=cut

sub retry_after ( $job, $delay ) {
    $job->retry( { delay => $delay } );
    return;
}

=func run_claude

C<($job, $config, %run)>.  Runs claude as L<App::Clod::Claude/run> does, with
the L</system_text> of the job's task as C<system>, and writes its progress to
the job notes.  With C<deps> in C<%run>, a directory that the worker owns at
the commit of C<dir>, as L</in_worktree> makes it, it first installs what the
spoke there needs, as L</spoke_deps> does, and the run gets that lib as its
L<App::Clod::Claude/spoke_lib>.  An undef C<deps> is none, and claude does not
get it.  A lib that the agent could change is noted,
and the run goes on without it.  Then it gets the perl of the floor of the
spoke, as L</prepare_floor_perl> does.  With one, the run gets its root as its
L<App::Clod::Claude/perlbrew_root>, and F<share/prompts/floor-perl.md> after
its system text, which says how to test with it.  A perl that it could not
get is noted, and the run goes on without it.  The run writes its transcript to the L</evidence> of the
job, which starts with the directory, the prompt, and the argument list of
claude, as L<App::Clod::Claude/command> builds it.  With telemetry
configured, the run gets the L</telemetry_attributes> of the job.  Returns
the outcome of L<App::Clod::Claude/run>, a hash reference.  When the run got a
perl of the floor, the outcome also has C<floor>: its C<root> and C<perl>, and
C<claude>, the L<App::Clod::Claude> of the run, whose environment
L</floor_tests> runs the tests with.  If the quota is paused or runs out, or Claude refuses the token, it
retries the job and returns undef instead, so the caller returns at once.  A
refused token starts a Claude outage, see L<App::Clod::Outage>.

Returns HashRef or undef: the outcome of the run, or undef when the job will
retry.

    my $outcome = App::Clod::Tasks::run_claude( $job, $config, dir => $tree, prompt => $text ) // return;

=cut

sub run_claude ( $job, $config, %run ) {
    my $minion = $job->minion;
    return retry_after( $job, 600 ) if App::Clod::Budget::paused($minion);
    my $claude = claude($config);
    my $floor;
    if ( defined( my $deps = delete $run{deps} ) ) {
        my $lib = eval { spoke_deps( $job, $config, $deps ) };
        log_note( $job, 'the run gets no lib of what the spoke needs: ' . ( split m{\n}, $@ )[0] ) if $@;
        $claude->spoke_lib($lib)                                                                   if defined $lib;
        $floor = eval { prepare_floor_perl( $job, $config, $deps ) };
        log_note( $job, 'the run gets no perl of the floor of the spoke: ' . ( split m{\n}, $@ )[0] ) if $@;
        $claude->perlbrew_root( $floor->{root} )                                                      if $floor;
    }
    $claude->env( { %{ $claude->env }, OTEL_RESOURCE_ATTRIBUTES => telemetry_attributes( $job, $config->{otel} ) } ) if %{ $config->{otel} };
    my $system  = join "\n\n", system_text( $config, $job->task ), ( $floor ? prompt( 'floor-perl', %$floor ) : () );
    my %args    = ( system => $system, %run );
    my $record  = evidence( $job, $config )->recorder( task => $job->task, dir => "$run{dir}", prompt => $run{prompt}, command => $claude->command(%args) );
    my $events  = 0;
    my $outcome = $claude->run(
        %args,
        on_event => sub ($event) {
            $record->($event);
            $job->note( progress => { events => $events, last => $event->{type}, at => time } ) if !( ++$events % 25 );
        },
    );
    $job->note( progress => { events => $outcome->{events}, done => time } );
    $outcome->{floor} = { %$floor, claude => $claude } if $floor;
    if ( $outcome->{unauthorized} ) {
        App::Clod::Outage::begin( $job, claude => $outcome->{result} // $outcome->{stderr} );
        log_note( $job, 'Claude refused the token; Claude work waits' );
        return retry_after( $job, $App::Clod::Outage::SECONDS );
    }
    if ( $outcome->{quota_reset} ) {
        App::Clod::Budget::pause( $minion, $outcome->{quota_reset} );
        if ( !$outcome->{ok} ) {
            log_note( $job, 'the Claude quota ran out; retrying after it resets' );
            return retry_after( $job, List::Util::max( 60, $outcome->{quota_reset} - time + 60 ) );
        }
    }
    return $outcome;
}

=func usage_of

C<(@outcomes)>.  The C<cost>, the last C<rate_limit>, and any C<quota_reset> of
the runs, as a list for a job result.

Returns a list of key and value pairs, for a hash: C<cost>, a Num, and
C<rate_limit> and C<quota_reset> when a run had them.

    my %usage = App::Clod::Tasks::usage_of(@outcomes);

=cut

sub usage_of (@outcomes) {
    my %usage = ( cost => List::Util::sum0( map { $_->{cost} // 0 } @outcomes ) );
    my ($last) = grep { $_->{rate_limit} } reverse @outcomes;
    $usage{rate_limit} = $last->{rate_limit} if $last;
    my ($reset) = grep { $_ } map { $_->{quota_reset} } @outcomes;
    $usage{quota_reset} = $reset if $reset;
    return %usage;
}

=func origin_of

C<($item)>.  C<Owner/Name#number>.

Returns Str, such as C<Owner/Name#12>.

    my $origin = App::Clod::Tasks::origin_of($item);

=cut

sub origin_of ($item) { return "$item->{repo}#$item->{number}" }

=func origin_url

C<($config, $item)>.  The web URL of the issue or pull request.

Returns Str, the URL under C<github_web>.

    my $url = App::Clod::Tasks::origin_url( $config, $item );

=cut

sub origin_url ( $config, $item ) {
    return "$config->{github_web}/$item->{repo}/" . ( $item->{is_pr} ? 'pull' : 'issues' ) . "/$item->{number}";
}

=func spokes

C<($minion, $config)>.  The spokes: C<spokes> from the configuration, except
those that the last C<spoke_sweep> dropped because they are not public, the
repositories that the sweep found in C<spoke_orgs>, and the L</made_repos>,
sorted and each once.  Before the first sweep finishes, only the configured
ones and the made ones.

Returns ArrayRef[Str], the C<Owner/Name> of each spoke.

    my $spokes = App::Clod::Tasks::spokes( $minion, $config );

=cut

sub spokes ( $minion, $config ) {
    my $swept   = last_result( $minion, 'spoke_sweep' ) // {};
    my $dropped = $swept->{dropped}                     // {};
    return [ sort( List::Util::uniq( ( grep { !$dropped->{$_} } @{ $config->{spokes} } ), @{ $swept->{repos} // [] }, made_repos( $minion, $swept ) ) ) ];
}

=func made_repos

C<($minion, $swept)>.  The repositories that a C<create_repo> job made, until
the sweep C<$swept> knows them.  A sweep knows a repository when it started
after the repository was made and listed its organization without an error.
From then on that sweep alone says whether it is a spoke, so a repository
that was archived later stops being one.  Until then, a notification about the
new repository, such as a review of its first pull request, is not lost as
"not a spoke".

Returns a list of Str, the C<Owner/Name> of each repository.

    my @made = App::Clod::Tasks::made_repos( $minion, $swept );

=cut

sub made_repos ( $minion, $swept ) {
    my $jobs = $minion->jobs( { tasks => ['create_repo'], states => ['finished'] } );
    my @made;
    while ( my $info = $jobs->next ) {
        my $result = $info->{result};
        next if ref $result ne 'HASH' || !$result->{created};
        my ($org) = split m{/}, $result->{repo};
        next if ( $swept->{started_at} // 0 ) > $result->{created_at} && !( $swept->{errors} // {} )->{$org};
        push @made, $result->{repo};
    }
    return @made;
}

=func is_spoke

C<($minion, $config, $repo)>.

Returns Bool, true when C<$repo> is one of the L</spokes>.

    my $known = App::Clod::Tasks::is_spoke( $minion, $config, 'Owner/Name' );

=cut

sub is_spoke ( $minion, $config, $repo ) {
    return List::Util::any { $_ eq $repo } @{ spokes( $minion, $config ) };
}

=func authorized

C<($config, $login)>.  True when the login is in C<authorized_users>.

Returns Bool.  An undefined login is not authorized.

    my $may = App::Clod::Tasks::authorized( $config, $login );

=cut

sub authorized ( $config, $login ) {
    return List::Util::any { $_ eq ( $login // q{} ) } @{ $config->{authorized_users} };
}

=func inbox_poll

Runs every minute from a Minion schedule, and reads GitHub no more often than
C<poll_interval> or C<X-Poll-Interval> allow.  Its result holds the cursor for
the next poll.  A notification is claimed with a Minion lock named after the
thread and its update time, so a second poll does not enqueue it twice.  A
notification on a closed issue or pull request makes no work, because closing
it settled the matter.

While no repository is a spoke, the poll does not read GitHub, and leaves every
notification unread for a later poll.  Its result is then the cursor before it,
with C<no_spokes_since>, the time that it first found no spoke.  If
C<spoke_orgs> names any organization, it also queues a C<spoke_sweep>, unless one
already waits or runs, so the first start does not wait for the sweep of the
next quarter hour.

Returns Bool, what C<finish> or C<fail> of L<Minion::Job> returns: true when Minion stored the new state of the job.

    my $ok = App::Clod::Tasks::inbox_poll( $job, $config );

=cut

sub inbox_poll ( $job, $config ) {
    my $minion = $job->minion;
    my $cursor = last_result( $minion, 'inbox_poll' ) // {};
    prune_history( $minion, q{inbox_poll} );
    my $interval = List::Util::max( $config->{poll_interval}, $cursor->{poll_interval} // 0 );
    if ( $cursor->{polled_at} && time - $cursor->{polled_at} < $interval ) {
        return $job->finish( { %$cursor, skipped => 1 } );
    }

    # A thread that is read before the spokes are known is marked read as "not a spoke", and lost.
    if ( !@{ spokes( $minion, $config ) } ) {
        my $sweeping = $minion->jobs( { tasks => ['spoke_sweep'], states => [qw{inactive active}] } )->total;
        $minion->enqueue('spoke_sweep') if @{ $config->{spoke_orgs} // [] } && !$sweeping;
        return $job->finish( { %$cursor, no_spokes_since => $cursor->{no_spokes_since} // time } );
    }

    my $gh = github($config);
    my ( $threads, $meta ) = $gh->notifications( $cursor->{last_modified} );
    my ( @queued, @ignored );
    for my $thread (@$threads) {
        my $outcome = eval { inbox_thread( $job, $config, $gh, $thread ) } // "failed: $@";
        if   ( $outcome =~ m{\A\d+\z} ) { push @queued,  $outcome }
        else                            { push @ignored, "$thread->{id}: $outcome" }
    }
    return $job->finish(
        {
            polled_at     => time,
            last_modified => $meta->{last_modified} // $cursor->{last_modified},
            poll_interval => $meta->{poll_interval} // $cursor->{poll_interval},
            scopes        => $meta->{scopes}        // $cursor->{scopes},
            threads       => scalar @$threads,
            queued        => \@queued,
            ignored       => \@ignored,
        }
    );
}

=func inbox_thread

C<($job, $config, $gh, $thread)>.  Turns one notification into a job.  Returns
the job id, or the reason it made none.

An assignment to a pull request becomes C<address_review> on the bot's own
pull request, by L</own_pull>, and a C<review> on any other.  A mention on a
pull request becomes C<address_review> when the bot can push to it, by
L</pushable_pull>, and a C<reply> when its head is in a fork.

Returns Str: the id of the job that it queued, which is all digits, or the
reason that it queued none.

    my $outcome = App::Clod::Tasks::inbox_thread( $job, $config, $gh, $thread );

=cut

# Returns the id of the job that it queued, or why it did not.
sub inbox_thread ( $job, $config, $gh, $thread ) {
    my $minion  = $job->minion;
    my $repo    = $thread->{repository}{full_name};
    my $reason  = $thread->{reason}  // q{};
    my $subject = $thread->{subject} // {};

    if ( !is_spoke( $minion, $config, $repo ) ) {
        $gh->mark_read( $thread->{id} );
        return "$repo is not a spoke";
    }
    my $claim = "thread:$thread->{id}:$thread->{updated_at}";
    return 'already handled' if !$minion->lock( $claim, $CLAIM_SECONDS );

    my $is_pr = ( $subject->{type} // q{} ) eq 'PullRequest' ? 1 : 0;
    my $kind  = $KIND{$reason};
    $kind = 'reply' if $kind && $kind eq 'address_review' && !$is_pr;
    my ($number) = ( $subject->{url} // q{} ) =~ m{/(\d+)\z};
    if ( !$kind || !$number ) {
        $gh->mark_read( $thread->{id} );
        return "nothing to do for reason '$reason'";
    }
    if ( ( $gh->issue( $repo, $number )->{state} // q{} ) eq 'closed' ) {
        $gh->mark_read( $thread->{id} );
        return "$repo#$number is closed";
    }

    my $requester = requester( $config, $gh, $repo, $number, $reason, $subject );
    if ( !authorized( $config, $requester ) ) {
        $gh->mark_read( $thread->{id} );
        return 'requested by ' . ( $requester // 'nobody known' ) . ', who is not authorized';
    }
    my $pull = $is_pr ? $gh->pull( $repo, $number ) : undef;
    if ( $is_pr && $kind eq 'fix' ) {
        $kind = own_pull( $config, $pull, $repo ) ? 'address_review' : 'review';
    }
    elsif ( $is_pr && $kind eq 'reply' ) {
        $kind = pushable_pull( $pull, $repo ) ? 'address_review' : 'reply';
    }

    my %item = (
        repo        => $repo,
        number      => 0 + $number,
        kind        => $kind,
        is_pr       => $is_pr,
        title       => $subject->{title},
        requester   => $requester,
        thread      => $thread->{id},
        comment_url => $subject->{latest_comment_url},
    );
    my $origin = origin_of( \%item );
    if ( $kind eq 'address_review' && ( my $queued = queued_address( $minion, $origin ) ) ) {
        $gh->mark_read( $thread->{id} );
        return "job $queued will answer $origin";
    }
    if ( $kind eq 'address_review' && !List::Util::any { @$_ } pending( $config, $gh, \%item, $pull ) ) {
        $gh->mark_read( $thread->{id} );
        return "nothing on $origin waits for an answer";
    }
    $gh->react( $repo, $number, 'eyes', $subject->{latest_comment_url} );
    my $task = $kind eq 'reply' ? 'reply' : $kind eq 'address_review' ? 'sort_review' : 'triage';
    my $id   = $minion->enqueue( $task => [ \%item ], { notes => { origin => $origin, kind => $kind } } );
    $gh->mark_read( $thread->{id} );
    log_note( $job, "queued job $id for $kind on $origin" );
    return $id;
}

=func queued_address

C<($minion, $origin)>.  The id of a job that has yet to read the conversation of
the pull request C<$origin> and answer it: a C<triage> of it for
C<address_review> that waits or runs, or a C<sort_review> or C<spoke_address>
of it that waits.  Undef if there is none.  A C<sort_review> or
C<spoke_address> that runs does not count: it read what was pending when it
started, so it does not answer a later comment.

Returns Int or undef: the id of the job, or undef when there is none.

    my $queued = App::Clod::Tasks::queued_address( $minion, 'Owner/Name#12' );

=cut

sub queued_address ( $minion, $origin ) {
    my $jobs = $minion->jobs( { tasks => [qw{triage sort_review spoke_address}], states => [qw{inactive active}] } );
    while ( my $info = $jobs->next ) {
        next if ( $info->{notes}{origin} // q{} ) ne $origin;
        next if $info->{task} eq 'triage' && ( $info->{notes}{kind} // q{} ) ne 'address_review';
        next if $info->{task} ne 'triage' && $info->{state} ne 'inactive';
        return $info->{id};
    }
    return;
}

=func requester

Who caused the notification: the user who made the assignment or the review
request, or the author of the latest comment.  The events API puts the assignee
in C<actor> of an assignment, so that user is in C<assigner>, and the one who
asked for a review is in C<review_requester>.

If C<latest_comment_url> names no comment, or names the pull request itself, the
author of the latest review or line comment on the pull request caused it.  A
review of an authorized user came with such a notification.

Returns Str or undef: the login, or undef when nobody is known.

    my $who = App::Clod::Tasks::requester( $config, $gh, $repo, $number, $reason, $subject );

=cut

sub requester ( $config, $gh, $repo, $number, $reason, $subject ) {
    my $bot = $config->{bot};
    if ( $reason eq 'assign' || $reason eq 'review_requested' ) {
        my $wanted  = $reason eq 'assign' ? 'assigned' : 'review_requested';
        my $field   = $reason eq 'assign' ? 'assignee' : 'requested_reviewer';
        my $by      = $reason eq 'assign' ? 'assigner' : 'review_requester';
        my ($event) = grep { ( $_->{event} // q{} ) eq $wanted && ( $_->{$field}{login} // q{} ) eq $bot } reverse @{ $gh->issue_events( $repo, $number ) };
        return $event ? $event->{$by}{login} : undef;
    }
    my $latest = $subject->{latest_comment_url} // q{};
    return $gh->get($latest)->{user}{login} if $latest ne q{} && $latest ne ( $subject->{url} // q{} );
    return if ( $subject->{type} // q{} ) ne 'PullRequest';

    my @said = (
        ( map { { by => $_->{user}{login}, at => $_->{created_at} } } @{ $gh->review_comments( $repo, $number ) } ),
        ( map { { by => $_->{user}{login}, at => $_->{submitted_at} } } @{ $gh->reviews( $repo, $number ) } ),
    );
    my $last = ( sort { ( $a->{at} // q{} ) cmp ( $b->{at} // q{} ) } @said )[-1];
    return $last ? $last->{by} : undef;
}

=func context

C<($config, $gh, $item)>.  The issue or pull request and the last twenty
entries of its L</conversation>, as Markdown for a prompt.

Returns Str, the Markdown.

    my $markdown = App::Clod::Tasks::context( $config, $gh, $item );

=cut

sub context ( $config, $gh, $item ) {
    my $issue = $gh->issue( $item->@{qw(repo number)} );
    my @said  = @{ conversation( $gh, $item ) };
    @said = @said[ -20 .. -1 ] if @said > 20;
    my @lines = ( "# $issue->{title}", "by $issue->{user}{login}, " . origin_url( $config, $item ), q{}, $issue->{body} // q{}, q{} );
    push @lines, '## ' . ( $_->{review} ? 'review' : 'comment' ) . " by $_->{user}{login}", q{}, $_->{body} // q{}, q{} for @said;
    return join "\n", @lines;
}

=func conversation

C<($gh, $item)>.  The comments on the issue or pull request, oldest first.  On
a pull request, the body of each review that has one is an entry too, with
C<review> set and C<created_at> from its C<submitted_at>.  Line comments are
not entries: they belong to their threads.

Returns ArrayRef[HashRef], each a comment as GitHub gives it, or a review.

    my $said = App::Clod::Tasks::conversation( $gh, $item );

=cut

sub conversation ( $gh, $item ) {
    my @said = @{ $gh->issue_comments( $item->@{qw(repo number)} ) };
    if ( $item->{is_pr} ) {
        push @said, map { { id => $_->{id}, user => $_->{user}, body => $_->{body}, created_at => $_->{submitted_at}, review => 1 } }
          grep { ( $_->{body} // q{} ) ne q{} } @{ $gh->reviews( $item->@{qw(repo number)} ) };
    }
    return [ sort { ( $a->{created_at} // q{} ) cmp ( $b->{created_at} // q{} ) || $a->{id} <=> $b->{id} } @said ];
}

=func default_branch

C<($gh, $repo)>.

Returns Str, the name of the default branch of C<$repo> on GitHub.

    my $base = App::Clod::Tasks::default_branch( $gh, 'Owner/Name' );

=cut

sub default_branch ( $gh, $repo ) { return $gh->repo($repo)->{default_branch} }

=func prepare_hub

C<($config, $gh, \@spokes, @fresh)>.  Makes sure that each spoke has a
reference worktree, writes the hub CLAUDE.md, and returns the hub directory and
a hash of repository to reference worktree.  It refreshes the reference of each
spoke of C<@fresh>, the repository of the request, and of a spoke that has no
reference yet.  The others are as L</refresh_references> left them, at most a
sweep old.

Triage reads every spoke to judge which ones a request needs, and does not
change any of them, so a reference a quarter of an hour old is good enough.  A
spoke run fetches its own worktree, so no change starts from it.

Returns Mojo::File and HashRef: the hub directory, then a hash of each
repository to its reference worktree, a Mojo::File.

    my ( $hub, $ref ) = App::Clod::Tasks::prepare_hub( $config, $gh, $spokes, $item->{repo} );

=cut

sub prepare_hub ( $config, $gh, $spokes, @fresh ) {
    my %fresh = map { $_ => 1 } grep { defined } @fresh;
    my %ref;
    for my $repo (@$spokes) {
        my $spoke = spoke( $config, $repo );
        $ref{$repo} = $fresh{$repo} || !-d $spoke->reference ? $spoke->refresh_reference( default_branch( $gh, $repo ) ) : $spoke->reference;
    }
    my $hub = Mojo::File->new( $config->{workspace}, 'hub' )->make_path;
    my $md  = App::Clod::Triage::hub_claude_md(
        $spokes,
        sub ($repo) {
            my $file = $ref{$repo}->child('CLAUDE.md');
            return App::Clod::Triage::intro( -e $file ? $file->slurp('UTF-8') : undef );
        }
    );
    $hub->child('CLAUDE.md')->spew( $md, 'UTF-8' );
    return ( $hub, \%ref );
}

=func spoke_briefing

C<($config)>.  The section of the triage prompt that says what every spoke run
is told by C<spoke_prompt>, and which tool spokes it gets a checkout of.  Each
part is there when its setting is, and the section is empty when neither is.

Returns Str, the section, or the empty string.

    my $briefing = App::Clod::Tasks::spoke_briefing($config);

=cut

sub spoke_briefing ($config) {
    my $told  = $config->{spoke_prompt} // q{};
    my @tools = @{ $config->{tool_spokes} };
    my @parts = (
        ( $told ne q{} ? prompt( 'triage-spoke-prompt', spoke_prompt => $told ) : () ),
        ( @tools ? prompt( 'triage-tool-spokes', tool_spokes => join q{, }, @tools ) : () ),
    );
    return join "\n", @parts;
}

=func creation

C<($minion, $config, $item)>.  What L<App::Clod::Triage/schema> is told that
the answer for this item may ask the hub to make.  For a new repository,
C<orgs>, which is C<spoke_orgs>.  It is not there when C<create_repos> is
false, or when the origin made one already, by L</made_for>.  For follow-up
issues, C<follow_ups>, how many this request may still file, which
is C<follow_up_max> less L</filed_for> the origin; it is not there when none
are left.  Empty for a review, which changes nothing.

Returns a list of key and value pairs, for a hash: C<orgs>, an ArrayRef[Str],
and C<follow_ups>, an Int, each when it is there.  The list is empty when
neither is.

    my %create = App::Clod::Tasks::creation( $minion, $config, $item );

=cut

sub creation ( $minion, $config, $item ) {
    return if $item->{kind} eq 'review';
    my $origin = origin_of($item);
    my $repo   = $config->{create_repos} && !made_for( $minion, $origin );
    my $issues = $config->{follow_up_max} - filed_for( $minion, $origin );
    return ( ( $repo ? ( orgs => $config->{spoke_orgs} ) : () ), ( $issues > 0 ? ( follow_ups => $issues ) : () ) );
}

=func made_for

C<($minion, $origin, $except)>.  How many repositories the C<create_repo>
jobs for the origin have made, whatever their state now, leaving out the job
C<$except>.  A job counts from the moment that it notes C<created>, so a job
that made its repository and then failed still counts.

Returns Int, the count of the repositories.

    my $made = App::Clod::Tasks::made_for( $minion, 'Owner/Name#12', $job->id );

=cut

sub made_for ( $minion, $origin, $except = 0 ) {
    my $jobs = $minion->jobs( { tasks => ['create_repo'] } );
    my $made = 0;
    while ( my $info = $jobs->next ) {
        $made++ if $info->{id} != $except && item_origin($info) eq $origin && $info->{notes}{created};
    }
    return $made;
}

=func filed_for

C<($minion, $origin, $except)>.  How many follow-up issues the
C<file_issues> jobs for the origin have filed, whatever their state now,
leaving out the job C<$except>.  Each issue counts from the moment that its
job notes it in C<filed>.

Returns Int, the count of the issues.

    my $filed = App::Clod::Tasks::filed_for( $minion, 'Owner/Name#12', $job->id );

=cut

sub filed_for ( $minion, $origin, $except = 0 ) {
    my $jobs  = $minion->jobs( { tasks => ['file_issues'] } );
    my $filed = 0;
    while ( my $info = $jobs->next ) {
        next if $info->{id} == $except || item_origin($info) ne $origin;
        $filed += keys %{ $info->{notes}{filed} // {} };
    }
    return $filed;
}

=func item_origin

C<($info)>.  The L</origin_of> the C<item> in the arguments of a job, from its
Minion info, or the empty string for a job without one.  The arguments say it
for every job that a change made, whether triage enqueued it or a person did.

Returns Str, the origin, or the empty string.

    my $origin = App::Clod::Tasks::item_origin( $minion->job($id)->info );

=cut

sub item_origin ($info) {
    my $item = ( $info->{args}[0] // {} )->{item};
    return ref $item eq 'HASH' ? origin_of($item) : q{};
}

=func written

C<($gh, $item)>.  What each person wrote on the issue or pull request: its
body, every entry of its L</conversation>, and on a pull request every line
comment of its review threads, each a C<{by, body}>.

Returns ArrayRef[HashRef], each a C<{by, body}>.

    my $written = App::Clod::Tasks::written( $gh, $item );

=cut

sub written ( $gh, $item ) {
    my $issue = $gh->issue( $item->@{qw(repo number)} );
    my @lines = $item->{is_pr} ? @{ $gh->review_comments( $item->@{qw(repo number)} ) } : ();
    return [ map { { by => $_->{user}{login} // q{}, body => $_->{body} // q{} } } $issue, @{ conversation( $gh, $item ) }, @lines ];
}

=func asked_for

C<($config, \@written, $entry, $what)>.  Dies unless the entry of
C<new_repos> or C<follow_ups>, which C<$what> names in the message, was asked
for by an authorized user: C<asked_by> must be in C<authorized_users>, and
C<quote> must be in something that C<asked_by> wrote, from L</written>, with
every run of white space as one space and none at either end.  So the hub
makes a repository or files an issue only when a person who may ask for one
did, in their own words.  The model cannot make that up from a task that
seems to want one, nor take it from the words of somebody else.

Returns 1 when an authorized user asked for the entry.

    App::Clod::Tasks::asked_for( $config, $written, $entry, $entry->{repo} );

=cut

sub asked_for ( $config, $written, $entry, $what ) {
    my $who = $entry->{asked_by};
    die "$who is not an authorized user, so $what cannot be made on their word\n" if !authorized( $config, $who );
    my $flat  = sub ($text) { return $text =~ s/\s+/ /gr =~ s/\A\ |\ \z//gr };
    my $quote = $flat->( $entry->{quote} );
    foreach my $message (@$written) {
        return 1 if $message->{by} eq $who && index( $flat->( $message->{body} ), $quote ) >= 0;
    }
    die "The quote that asks for $what is not in anything that $who wrote here; ask for it only when they did\n";
}

=func triage

Refreshes a reference worktree of every spoke, writes the hub CLAUDE.md, and
asks the triage question with read-only tools.  An answer that does not pass
L<App::Clod::Triage/validate> gets one more try, with the error.  A run that
fails, with no answer to judge, fails the job at once with its stderr.  Then it
enqueues the work: C<kickback> for upstream or clarify, one C<spoke_review> for
a review, and otherwise a chain of C<spoke_fix> or C<spoke_address> jobs, each
the parent of the next, and a C<report> after them all.

When L</creation> allows it, the answer may also ask for new repositories, in
C<new_repos>, and for follow-up issues, in C<follow_ups>.  Each one must pass
L</asked_for> as well, or the answer is rejected like one that breaks the
schema.  Then a C<create_repo> job for each new repository comes before the
chain, as the parents of its first job, and one C<file_issues> job files the
follow-up issues after the new repositories are made.  An answer of scope
C<follow_up> has no chain and no C<report>: filing the issues settles it.

Returns Bool, what C<finish> or C<fail> of L<Minion::Job> returns: true when Minion stored the new state of the job.  Returns nothing when the job retries instead, because claude was out of quota or another job held the lock.

    my $ok = App::Clod::Tasks::triage( $job, $config, $item );

=cut

sub triage ( $job, $config, $item ) {
    my $gh     = github($config);
    my $spokes = spokes( $job->minion, $config );
    my ( $hub, $ref ) = prepare_hub( $config, $gh, $spokes, $item->{repo} );
    my %create  = creation( $job->minion, $config, $item );
    my $written = %create ? written( $gh, $item ) : [];
    my %vars    = (
        kind           => $item->{kind},
        origin         => origin_of($item),
        repo           => $item->{repo},
        requester      => $item->{requester},
        owners         => join( q{, }, @{ $config->{owners} } ),
        context        => context( $config, $gh, $item ),
        spoke_briefing => spoke_briefing($config),
        new_repos      => $create{orgs}       ? prompt( 'triage-new-repos',  orgs => join( q{, }, @{ $create{orgs} } ) ) : q{},
        follow_ups     => $create{follow_ups} ? prompt( 'triage-follow-ups', max  => $create{follow_ups} )               : q{},
    );

    my ( @outcomes, $answer, $error );
    for my $attempt ( 1 .. 2 ) {
        my $outcome = run_claude(
            $job, $config,
            dir             => $hub,
            prompt          => prompt( triage => %vars, retry => $attempt > 1 ? "\nYour last answer was rejected: $error\n" : q{} ),
            tools           => $config->{claude}{read_tools},
            permission_mode => 'default',
            add_dirs        => [ map { "$_" } values %$ref ],
            schema          => App::Clod::Triage::claude_schema( $spokes, %create ),
        ) // return;
        push @outcomes, $outcome;
        return $job->fail( { error => "the triage run failed: $outcome->{stderr}", usage_of(@outcomes) } ) if !$outcome->{ok};
        $answer = eval {
            my $valid = App::Clod::Triage::validate( $outcome->{structured}, $spokes, %create );
            foreach my $new    ( @{ $valid->{new_repos} } )  { asked_for( $config, $written, $new,    $new->{repo} ) }
            foreach my $follow ( @{ $valid->{follow_ups} } ) { asked_for( $config, $written, $follow, qq{the follow-up issue "$follow->{title}"} ) }
            $valid;
        };
        last if $answer;
        $error = $@;
    }
    return $job->fail( { error => "triage gave no usable answer: $error", usage_of(@outcomes) } ) if !$answer;
    $job->note( scope => $answer->{scope}, triage => $answer );
    log_note( $job, "scope $answer->{scope}: $answer->{reason}" );

    my @children = plan_children( $job, $item, $answer );
    $job->note( children => \@children );
    return $job->finish( { triage => $answer, children => \@children, usage_of(@outcomes) } );
}

=func plan_children

C<($job, $item, $answer)>.  Enqueues the jobs that the triage answer calls for,
and returns their ids.

Returns a list of Int, the ids of the jobs that it queued: the C<create_repo>
jobs, the C<file_issues> job, then the chain and the C<report>.

    my @children = App::Clod::Tasks::plan_children( $job, $item, $answer );

=cut

sub plan_children ( $job, $item, $answer ) {
    my $minion = $job->minion;
    my %notes  = ( origin => origin_of($item), triage_job => $job->id );
    if ( $answer->{scope} eq 'upstream' || $answer->{scope} eq 'clarify' ) {
        return $minion->enqueue( kickback => [ { item => $item, triage => $answer } ], { notes => \%notes } );
    }

    my @repos = @{ $answer->{repos} };
    if ( $item->{kind} eq 'review' ) {
        my ($own)   = grep { $_->{repo} eq $item->{repo} } @repos;
        my @related = map  { $_->{repo} } grep { $_->{repo} ne $item->{repo} } @repos;
        my $args    = { item => $item, repo => $item->{repo}, instructions => $own ? $own->{instructions} : $answer->{reason}, related => \@related };
        return $minion->enqueue( spoke_review => [$args], { notes => { %notes, repo => $item->{repo} } } );
    }

    # Answering a review starts in the pull request's own repository, unless filing settles it.
    if ( $item->{kind} eq 'address_review' && $answer->{scope} ne 'follow_up' ) {
        my ($own) = grep { $_->{repo} eq $item->{repo} } @repos;
        @repos = ( $own // { repo => $item->{repo}, instructions => $answer->{reason} }, grep { $_->{repo} ne $item->{repo} } @repos );
    }

    # Every new repository is made before the first spoke runs.
    my @new  = @{ $answer->{new_repos} // [] };
    my %new  = map { $_->{repo} => 1 } @new;
    my @made = map {
        local ($_) = $_;
        my %args = ( item => $item, %$_{qw{org name description module private asked_by}} );
        $minion->enqueue( create_repo => [ \%args ], { notes => { %notes, repo => $_->{repo} } } );
    } @new;
    my @issues = @{ $answer->{follow_ups} // [] };
    my @filing = @issues ? $minion->enqueue( file_issues => [ { item => $item, issues => \@issues } ], { notes => \%notes, @made ? ( parents => [@made] ) : () } ) : ();

    my ( @ids, $parent );
    for my $entry (@repos) {
        my $task    = $item->{kind} eq 'address_review' && $entry->{repo} eq $item->{repo} ? 'spoke_address' : 'spoke_fix';
        my @parents = $parent                                                              ? ($parent)       : @made;
        my $id      = $minion->enqueue(
            $task => [ { item => $item, repo => $entry->{repo}, instructions => $entry->{instructions}, $new{ $entry->{repo} } ? ( created => 1 ) : () } ],
            { notes => { %notes, repo => $entry->{repo} }, @parents ? ( parents => \@parents ) : () }
        );
        push @ids, $id;
        $parent = $id;
    }
    push @ids, $minion->enqueue( report => [ { item => $item } ], { parents => [@ids], lax => 1, notes => \%notes } ) if @ids;
    return ( @made, @filing, @ids );
}

=func parent_results

C<($job)>.  The results of the parents of the job, where they are hashes.

Returns a list of HashRef, one result for each parent that has a hash.

    my @prior = App::Clod::Tasks::parent_results($job);

=cut

sub parent_results ($job) {
    my $minion = $job->minion;
    return map {
        local ($_) = $_;
        my $parent = $minion->job($_);
        my $result = $parent ? $parent->info->{result} : undef;
        ref $result eq q{HASH} ? $result : ();
    } @{ $job->info->{parents} // [] };
}

=func ancestor_results

C<($job)>.  The results of the parents of the job, of their parents, and so
on, where they are hashes: the nearest first, each job once.

Returns a list of HashRef, the results.

    my @earlier = App::Clod::Tasks::ancestor_results($job);

=cut

sub ancestor_results ($job) {
    my $minion = $job->minion;
    my @queue  = @{ $job->info->{parents} // [] };
    my ( %seen, @results );
    while ( defined( my $id = shift @queue ) ) {
        next if $seen{$id}++;
        my $earlier = $minion->job($id) or next;
        my $info    = $earlier->info;
        push @results, $info->{result} if ref $info->{result} eq q{HASH};
        push @queue,   @{ $info->{parents} // [] };
    }
    return @results;
}

=func tool_branch

C<($job, $gh, $tool)>.  The branch for a worktree of a tool spoke: the branch
of the nearest earlier job of the chain that left one in that repository, so
that a run uses what an earlier spoke of the same change just added, else the
default branch.  A C<spoke_fix> result names a branch only when it pushed one,
and a C<spoke_address> result names the branch of the pull request that it
answers.

Returns Str, the name of the branch.

    my $branch = App::Clod::Tasks::tool_branch( $job, $gh, 'Owner/Tools' );

=cut

sub tool_branch ( $job, $gh, $tool ) {
    my ($earlier) = grep { ( $_->{repo} // q{} ) eq $tool && $_->{branch} } ancestor_results($job);
    return $earlier ? $earlier->{branch} : default_branch( $gh, $tool );
}

=func tools_note

C<(\@checkouts)>.  The paragraph of a spoke prompt that names where each tool
spoke is checked out, or empty when there is none.

Returns Str, the paragraph, or the empty string.

    my $note = App::Clod::Tasks::tools_note( \@checkouts );

=cut

sub tools_note ($checkouts) {
    return q{} if !@$checkouts;
    return join "\n",
      'These repositories are checked out for their tools, each in a directory added to this session and made for this run alone:',
      ( map { "- $_->{repo} in $_->{dir}, at $_->{branch}" } @$checkouts ),
      'Use their tools, but do not change them: each checkout is removed when this run ends.';
}

=func in_worktree

C<($job, $config, $repo, \%how, $work)>.  Takes the lock of L</work_lock>, makes a
worktree with the options in C<%how>, or a clone with C<agent>, as
L<App::Clod::Spoke/worktree> says, and a worktree of each tool spoke at its
L</tool_branch>, runs C<< $work->($spoke, $tree, \%tools) >>, and removes every
worktree and clone and the directory of the job under F<work/> whatever
happened.  A worktree that git will not remove is deleted with the rest and
pruned from its bare clone, so that it holds no branch.  C<%tools> has C<add_dirs>, the tool
worktrees for the run, C<note>, the L</tools_note> for its prompt,
C<checkouts>, a hash for each worktree with C<repo>, C<spoke> and C<dir>, the
spoke of the run first, as L</declared_rules> takes them, and C<scratch>.  The
spoke's own repository gets no second worktree when it is a tool spoke.  If
another job holds the lock, the job retries later.

With C<deps> true in C<%how>, C<%tools> also has C<deps>, the directory in
which the worker reads what the spoke needs, as L</run_claude> does.  That is
C<$tree> when the worker owns it.  For a clone of the agent, it is a worktree
at the same start point, as L<App::Clod::Spoke/start_point> names it, which
the worker makes and seals under F<.deps> in the directory of the job, and
removes with the rest.  C<dzil> runs git, and the worker runs no git in a
clone of the agent, as L<App::Clod::Spoke/THE AGENT ACCOUNT> says.  A patch
that the run applies to C<$tree> does not reach that worktree.  Without
C<deps>, C<%tools> has no C<deps>.

C<scratch> is the absolute path of an empty directory that L</make_scratch>
makes, for the files that a run that changes the spoke writes and does not
commit, such as the output of a command.  L</fix_run> and L</address_run> add
it to the session, name it in the prompt, from F<share/prompts/scratch.md>,
and make it the C<TMPDIR> of the run.  Claude Code checks the target of a
redirect such as C<< > /tmp/out >> against the directories of the session, so
a run with no person to ask cannot write to F</tmp>.  A run that only reads
does not get it.  It is removed with the rest.

Before it removes anything, it runs the L</clean_up> of the worktrees, so that
what a run made outside them goes too, also when the run failed.  A directory
that an earlier attempt of the job left, because its worker was killed, gets
L</sweep_root> first.

With C<at>, C<%how> also has C<onto>, the branch that the commit goes to,
which names the lock.  The worktree does not get it.

The lock keeps two jobs from working on one branch, or on one pull request, at
once.  git refuses to check out one branch in two worktrees, and two jobs that
pushed to one branch would each push over the other, or reply twice to one
review.  Jobs on different branches of one repository run at once.  Each has
its own clone or worktree, and what they share in the bare clone is safe
without the lock: L<App::Clod::Spoke/worktree> fetches and adds the worktree or
the clone under L<App::Clod::Spoke/locked>, the author is set once by the
fetch, and each branch, each L</kept_ref> and each
L<App::Clod::Spoke/handback_ref> belongs to one job.  A commit runs the hooks
of its own clone or worktree, as L<App::Clod::Spoke/HOOKS> says, so nothing
that one job installs reaches the commits of another.

A tool worktree is made without a lock.  It is detached, so it holds no
branch, and nothing is pushed from it, and taking a lock would hold every run
on that branch back while any job works in a tool spoke, for up to four hours.

Returns Any: the list that C<$work> returns, or nothing when another job holds
the lock and the job will retry.  Dies with the error of C<$work>, or of a
tool worktree that could not be made, after it removed the work.

    return App::Clod::Tasks::in_worktree( $job, $config, $repo, { branch => $branch, base => $base, agent => 1 }, $work );

=cut

our $SCRATCH = '.scratch';
our $DEPS    = '.deps';

sub in_worktree ( $job, $config, $repo, $how, $work ) {
    my %opt   = %$how;
    my $guard = $job->minion->guard( work_lock( $repo, \%opt ), $WORK_LOCK_SECONDS );
    return retry_after( $job, 120 ) if !$guard;
    delete $opt{onto};
    my $want_deps = delete $opt{deps};
    my $root      = Mojo::File->new( $config->{workspace}, 'work', $job->id );
    sweep_root( $job, $config, $root ) if -d $root;
    my $spoke = spoke( $config, $repo );
    my @made  = ( { repo => $repo, spoke => $spoke, dir => $root->child($repo) } );
    my $tree  = $spoke->worktree( $made[0]{dir}, %opt );
    my @deps;
    my @out = eval {
        my $gh = github($config);
        for my $tool ( grep { $_ ne $repo } @{ $config->{tool_spokes} } ) {
            my %checkout = ( repo => $tool, spoke => spoke( $config, $tool ), dir => $root->child($tool), branch => tool_branch( $job, $gh, $tool ) );
            push @made, \%checkout;
            $checkout{spoke}->worktree( $checkout{dir}, detach => $checkout{branch} );
        }
        my @checkouts = @made[ 1 .. $#made ];
        my $scratch   = make_scratch( $config, $root );
        my %deps;
        if ( $want_deps && $spoke->by_agent("$tree") ) {
            push @deps, { repo => $repo, spoke => $spoke, dir => $root->child( $DEPS, $repo ) };
            %deps = ( deps => $spoke->worktree( $deps[0]{dir}, at => App::Clod::Spoke::start_point(%opt) )->to_string );
        }
        elsif ($want_deps) { %deps = ( deps => "$tree" ) }
        $work->( $spoke, $tree, { add_dirs => [ map { "$_->{dir}" } @checkouts ], note => tools_note( \@checkouts ), checkouts => [@made], scratch => $scratch, %deps } );
    };
    my $err = $@;
    wait_leftovers( $job, $config, $root );
    clean_up( $job, $config, $root, @made );
    remove_work( $config, $root, @made, @deps );
    die $err if $err;
    return @out;
}

=func make_scratch

C<($config, $root)>.  Makes the scratch directory of a run with C<mktemp -d>
under C<$SCRATCH_BASE>, as the account that claude runs as, and returns its
path.  C<$SCRATCH> in C<$root>, the directory of the job, becomes a symbolic
link to it, so that L</scratch_of> finds it there, also after a worker that
was killed.  The name of the link begins with a dot, so it is no name of an
owner on GitHub, and no checkout has it.  When the link cannot be made, it
removes the directory again, as L</remove_work> does, and dies.

The account of the run owns the directory, and root owns F</tmp> above it.
The directory of the job is not a place for it, because the worker owns that
directory and each one above it.  L<App::Clod::Spoke/exposed> refuses a git
command under a directory that another account owns, and the tests of a
spoke that run that code run as the account of the run, under its
C<TMPDIR>.

The directory has mode 0710, so the group of the account of the run can
enter it and cannot list it.  The account that the guests of a scratch
configuration of trog-provisioner fetch their payload as is in that group,
and the payload is under the directory.

Returns Str, the absolute path of the scratch directory.

    my $scratch = App::Clod::Tasks::make_scratch( $config, $root );

=cut

our $SCRATCH_BASE = '/tmp';

sub make_scratch ( $config, $root ) {
    my $claude = claude($config);
    chomp( my $dir = $claude->as_account_run( qw{mktemp -d}, "$SCRATCH_BASE/clod-scratch.XXXXXXXXXX" ) );
    $claude->as_account_run( qw{chmod 0710}, $dir );
    return $dir if symlink $dir, $root->child($SCRATCH);
    my $why = $!;
    warn "could not remove $dir: $@" if !eval { $claude->as_account_run( qw{rm -rf --}, $dir ); 1 };
    die "cannot link the scratch directory $dir from $root: $why\n";
}

=func scratch_of

C<($root)>.  The scratch directory that L</make_scratch> linked from the
directory of the job C<$root>, or undef when there is no link, or when the
link names a path that L</make_scratch> does not make.  The account of the
run can write C<$root>, so the link is checked before anything removes what
it names.

Returns Str or undef: the path, or undef when there is none.

    my $scratch = App::Clod::Tasks::scratch_of($root);

=cut

sub scratch_of ($root) {
    my $dir    = readlink $root->child($SCRATCH) // return;
    my $prefix = "$SCRATCH_BASE/clod-scratch.";
    return if index( $dir, $prefix ) != 0;
    return substr( $dir, length $prefix ) =~ m{\A[[:alnum:]]+\z} ? $dir : undef;
}

=func work_lock

C<($repo, \%how)>.  The name of the Minion lock that L</in_worktree> takes for
a worktree of C<$repo> with the options in C<%how>.  It names the branch that
the job works on: the one that C<branch> or C<existing> checks out, the one
that C<detach> reads, or C<onto>, the one that the commit of C<at> goes to.  A
worktree of C<pull> names the pull request, because the job reviews it, and
its head can be in another repository.  Dies when C<%how> names neither.

A detached worktree holds no branch for git, but its job still works on one.
L</sort_review> reads the branch of a pull request and replies to
its reviews, and a L</spoke_address> on that branch replies to the same ones.

Returns Str, the name of the lock.

    my $lock = App::Clod::Tasks::work_lock( 'Owner/Name', { branch => 'clod/1-title' } );

=cut

sub work_lock ( $repo, $how ) {
    return "pull:$repo#$how->{pull}" if $how->{pull};
    my $branch = $how->{branch} // $how->{existing} // $how->{detach} // $how->{onto} // die "a worktree of $repo names no branch to lock\n";
    return "branch:$repo:$branch";
}

=func wait_leftovers

C<($job, $config, $root)>, the directory of a job under F<work/>.  Waits up to
C<$LEFTOVER_SECONDS> for each process of the account that claude runs as whose
directory, or whose C<TMPDIR>, is C<$root>, the scratch directory that
L</scratch_of> finds, or a directory under one of them.  Then it stops what is
left: a TERM, and a KILL ten seconds later.  F<clod-wait-leftovers> of
F<share/agent-bin> does this, as that account, so it sees only the processes
of that account, and of this job.

A run can leave such a process when it ends, such as a git hook that
continues in the background, or a command that claude started in the
background.  L</clean_up> and L</remove_work> come after the wait, so they
remove nothing that a process of the run still writes in.  The job notes how
long it waited and for what, each process that it stopped, and a wait that
failed.

    App::Clod::Tasks::wait_leftovers( $job, $config, $root );

=cut

our $LEFTOVER_SECONDS = 1_800;

my $LEFTOVERS = 'clod-wait-leftovers';

sub wait_leftovers ( $job, $config, $root ) {
    my $claude = claude($config);
    my @dirs   = ( $root->to_abs->to_string, scratch_of($root) // () );
    my $out    = eval { $claude->as_account_in( q{.}, $LEFTOVER_SECONDS + 60, '/usr/bin/env', $claude->program_args($LEFTOVERS), $LEFTOVER_SECONDS, @dirs ) };
    if ( !defined $out ) {
        log_note( $job, 'could not wait for what the run left running: ' . ( split m{\n}, $@ )[0] );
        return;
    }
    for my $line ( split m{\n}, $out ) { log_note( $job, $line ) }
    return;
}

=func clean_up

C<($job, $config, $root, @checkouts)>, the directory of a job under F<work/>
and its C<checkouts>, as L</in_worktree> makes them.  Runs each program that
the F<clod.json> of a checkout names in C<cleanup>, from the top of that
checkout, as the account that claude runs as, with the scratch directory of
the run, as L</scratch_of> finds it, as its one argument.  When the run got no
scratch directory, the argument is the path of C<$SCRATCH> in C<$root>, where
nothing is.  A program is for what a run of
that repository makes outside the directory of the job, such as a guest on a
hypervisor, and finds what to remove in the scratch directory.  It runs after
every run, whether the run passed, failed or timed out, and it must succeed
when the run made nothing.

The paths are read and checked as L</declared_paths> does for C<run>, from the
default branch.  The program that runs is the one in the worktree, which the
run can change.  It runs as the account of the run, so it can do no more than
the run itself could.  A checkout that is no longer a directory is skipped.
Each program gets C<$CLEANUP_SECONDS>.  A program that fails, or a
F<clod.json> that cannot be read, is noted on C<$job> with the first line of
why, and the rest still run.

    App::Clod::Tasks::clean_up( $job, $config, $root, @checkouts );

=cut

our $CLEANUP_SECONDS = 1_800;

sub clean_up ( $job, $config, $root, @checkouts ) {
    my @declaring = grep { -d $_->{dir} } @checkouts;
    return if !@declaring;
    my $gh      = github($config);
    my $claude  = claude($config);
    my $scratch = scratch_of($root) // $root->child($SCRATCH)->to_abs->to_string;
    for my $checkout (@declaring) {
        my $repo  = $checkout->{repo};
        my @paths = eval { declared_paths( $job, $checkout->{spoke}, default_branch( $gh, $repo ), 'cleanup' ) };
        if ( my $err = $@ ) {
            log_note( $job, "runs no cleanup from clod.json of $repo, because " . ( split m{\n}, $err )[0] );
            next;
        }
        my $dir = $checkout->{dir}->to_abs->to_string;
        for my $path (@paths) {
            next if eval { $claude->as_account_in( $dir, $CLEANUP_SECONDS, "$dir/$path", $scratch ); 1 };
            log_note( $job, "the cleanup $path of $repo failed: " . ( split m{\n}, $@ )[0] );
        }
    }
    return;
}

=func remove_work

C<($config, $root, @checkouts)>, as L</clean_up> takes them.  First
uninstalls the plugins that Claude Code installed for the project in each
checkout, as L<App::Clod::Claude/forget_plugins> does.  Then it removes each
worktree and clone, as L<App::Clod::Spoke/remove_worktree> does, then the
scratch directory that L</scratch_of> finds, then C<$root>, and prunes the bare
clone of each checkout.  A worktree that git will not remove is deleted with
the rest, and the prune takes it out of its bare clone, so that it holds no
branch.  A worktree that the run added in its scratch directory, such as a
copy of the tree without its changes, is a worktree of the clone of the run,
and goes with the two.

The account that claude runs as removes the scratch directory with C<rm -rf>,
as it removes its clone, because C<mktemp -d> lets no other account into it.
It removes C<$SCRATCH> in C<$root> the same way when that is a directory and
not a link.  A job of an older release has such a directory, and Claude Code
made a directory in it, for its own temporary files, that only that account
can enter.  A failure is a warning, and the rest is still removed.

    App::Clod::Tasks::remove_work( $config, $root, @checkouts );

=cut

sub remove_work ( $config, $root, @checkouts ) {
    my @dirs = grep { -d } map { local ($_) = $_; $_->{dir}->to_abs->to_string } @checkouts;
    warn "could not uninstall the plugins of the project in @dirs: $@" if !eval { claude($config)->forget_plugins(@dirs); 1 };
    for my $made (@checkouts) {
        next if eval { $made->{spoke}->remove_worktree( $made->{dir} ); 1 };
        warn "could not remove $made->{dir}: $@";
    }
    my $old = $root->child($SCRATCH);
    for my $scratch ( scratch_of($root) // (), ( -d $old && !-l $old ? "$old" : () ) ) {
        warn "could not remove $scratch: $@" if !eval { claude($config)->as_account_run( qw{rm -rf --}, $scratch ); 1 };
    }
    $root->remove_tree;
    foreach my $made (@checkouts) { $made->{spoke}->prune_worktrees }
    return;
}

=func sweep_work

C<($job, $config)>.  For each directory under F<work/> of the workspace whose
job no longer waits or runs, such as the job of a worker that was killed before
L</in_worktree> removed it, runs L</sweep_root>.  A job that Minion no longer
has counts as one that no longer runs.  Returns the ids of the directories that
it removed.

Returns a list of Str, the ids, or nothing when there is no F<work/>.

    my @swept = App::Clod::Tasks::sweep_work( $job, $config );

=cut

our %STILL_RUNS = map { $_ => 1 } qw{inactive active};

sub sweep_work ( $job, $config ) {
    my $work = Mojo::File->new( $config->{workspace}, 'work' );
    return if !-d $work;
    my @swept;
    for my $root ( sort { $a cmp $b } grep { -d } $work->list( { dir => 1 } )->each ) {
        my $id    = $root->basename;
        my $other = $id =~ m{\A[[:digit:]]+\z} ? $job->minion->job($id) : undef;
        next if $other && $STILL_RUNS{ $other->info->{state} };
        sweep_root( $job, $config, $root );
        push @swept, $id;
    }
    return @swept;
}

=func sweep_root

C<($job, $config, $root)>.  Runs L</clean_up> and L</remove_work> on the
directory of a job that a run left behind.  A checkout is a directory under
C<$root>, one or two levels down, that holds a F<.git>, and its repository is
its path under C<$root>, as L</in_worktree> makes them.

    App::Clod::Tasks::sweep_root( $job, $config, $root );

=cut

sub sweep_root ( $job, $config, $root ) {
    my @checkouts = map {
        local ($_) = $_;
        my $repo = $_->to_rel($root)->to_string;
        +{ repo => $repo, spoke => spoke( $config, $repo ), dir => $_ }
    } sort { $a cmp $b } grep { local ($_) = $_; -e $_->child('.git') } $root->list_tree( { dir => 1, max_depth => 2 } )->each;
    wait_leftovers( $job, $config, $root );
    clean_up( $job, $config, $root, @checkouts );
    remove_work( $config, $root, @checkouts );
    return;
}

=func slug

C<($text)>.  A branch-name form of a title: lowercase ASCII letters and digits,
with a dash for each run of anything else, and at most forty characters, so
that the branch reads well in the lists of GitHub.  Empty when the title has no
such letter or digit, or there is no title.

Returns Str, the slug, or the empty string.

    my $slug = App::Clod::Tasks::slug('Fix the login page');

=cut

sub slug ($text) {
    my $slug = lc( $text // q{} ) =~ s/[^[:lower:][:digit:]]+/-/gr;
    $slug =~ s/\A-+|-+\z//g;
    return substr( $slug, 0, 40 ) =~ s/-+\z//r;
}

=func reviewers

C<($config, $who)>.  Whom a pull request that the hub opens is assigned to, so
that it reaches somebody's notifications: C<$who>, the person who asked for
it.  With the login with GitHub, C<$who> is a GitHub login that GitHub
vouched for, so it is the one, also for a member of an organization of
C<owners> who is not in C<authorized_users>.  Otherwise the login of the
dashboard need not be one of GitHub, so C<$who> is the one if it is in
C<authorized_users>, and else every one of them.

Returns a list of Str, the logins.

    my @logins = App::Clod::Tasks::reviewers( $config, $item->{requester} );

=cut

sub reviewers ( $config, $who ) {
    return ($who) if defined $who && App::Clod::Config::uses_github($config);
    return authorized( $config, $who ) ? ($who) : @{ $config->{authorized_users} };
}

=func assign_to

C<($job, $gh, $repo, $number, @logins)>.  Assigns the issue or pull request to
C<@logins>.  A failure goes to the log of the job and does not fail it,
because what it assigns is open by then.

    App::Clod::Tasks::assign_to( $job, $gh, 'Owner/Name', 12, @logins );

=cut

sub assign_to ( $job, $gh, $repo, $number, @logins ) {
    return                                                                                   if !@logins;
    log_note( $job, "could not assign $repo#$number to @logins: " . ( split m{\n}, $@ )[0] ) if !eval { $gh->assign( $repo, $number, @logins ); 1 };
    return;
}

=func kept_ref

C<($job)>.  The ref in the bare clone that holds the commits of the job while
its push waits for a retry: F<refs/clod/kept/E<lt>idE<gt>>.  A fetch prunes
only F<refs/remotes>, so it keeps them.

Returns Str, the name of the ref.

    my $ref = App::Clod::Tasks::kept_ref($job);

=cut

sub kept_ref ($job) { return 'refs/clod/kept/' . $job->id }

=func kept

C<($job, $spoke)>.  The work that an earlier try of the job kept when its push
failed, as L</push_or_keep> noted it.  Undef if there is none, or if its commit
is gone from the bare clone.

Returns HashRef or undef: the note C<kept>, or undef.

    my $kept = App::Clod::Tasks::kept( $job, $spoke );

=cut

sub kept ( $job, $spoke ) {
    my $kept = $job->info->{notes}{kept} // return;
    return if !eval { $spoke->git( q{-C}, $spoke->mirror->to_string, qw{rev-parse --verify --quiet}, kept_ref($job) . '^{commit}' ); 1 };
    return $kept;
}

=func push_or_keep

C<($job, $spoke, $tree, $branch, \%work)>.  Pushes the worktree HEAD to
C<$branch>.  If the push fails, the commits stay under L</kept_ref>, and the
note C<kept> of the job holds C<%work> and C<sha>, the commit.  Then it dies
with the error of the push, so the job fails, and a retry of it can push the
same work without a second claude run.  C<%work> holds what the job needs
after the push: the C<answer> of the run, C<commits> and C<usage>.  The work
of an answer to a review also has C<onto>, the head of the branch on GitHub
that the work started from.  After a push that works, it drops what an earlier
try kept.

    App::Clod::Tasks::push_or_keep( $job, $spoke, $tree, $branch, $work );

=cut

sub push_or_keep ( $job, $spoke, $tree, $branch, $work ) {
    if ( eval { $spoke->push_branch( $tree, $branch ); 1 } ) {
        if ( $job->info->{notes}{kept} ) {
            $spoke->git( q{-C}, $spoke->mirror->to_string, qw{update-ref -d}, kept_ref($job) );
            $job->note( kept => undef );
        }
        return;
    }
    my $error = $@;
    my $sha   = $spoke->head($tree);
    $spoke->git( q{-C}, $spoke->mirror->to_string, 'update-ref', kept_ref($job), $sha );
    $job->note( kept => { %$work, sha => $sha } );
    log_note( $job, "kept $sha for a retry, because the push failed" );
    die $error;
}

=func branch_packages

C<($job, $config, $tree)>.  What the host lacks of the system packages that the
branch in C<$tree> declares, as L</lacks_of> finds it.  The declaration comes
from the worktree, so a change that adds a dependency gets it before the
branch merges.  Undef when C<system_packages> is not configured, and when
the host has every package and archive that the branch declares.  A
declaration that cannot be read or resolved is not a missing package: the job
notes why, and this returns undef.  Otherwise its C<missing> is not empty.

Returns HashRef or undef: what L</lacks_of> returns, or undef.

    my $lacks = App::Clod::Tasks::branch_packages( $job, $config, $tree );

=cut

sub branch_packages ( $job, $config, $tree ) {
    return if !$config->{system_packages};
    my $lacks;
    my $read = eval {
        my $declared = Dist::Conformance::Check::SystemPackages->declared("$tree");
        $lacks = lacks_of( $config, $declared, { App::Clod::Packages::os_release() } );
        1;
    };
    my $why = $read ? ( $lacks // {} )->{error} : $@;
    if ( defined $why ) {
        log_note( $job, 'cannot tell whether the host has the system packages of the branch: ' . ( split m{\n}, $why )[0] );
        return;
    }
    return $lacks && @{ $lacks->{missing} } ? $lacks : undef;
}

=func declared_programs

C<($job, $config, $tree)>.  The programs that a run in C<$tree> may run with
any arguments, once each.  L</fix_run> and L</address_run> read them before
the run, and give the run the rule C<Bash(PROGRAM:*)> for each one, as
L</change_tools> makes it.  A program is the first word of the C<test> of a
system package that the branch declares and that resolves on this host, as
L</resolved> resolves it.  It gets a rule only when all of these hold:

=over

=item *

It is a bare name, as C<$BARE_NAME> matches it: no C</>, and nothing that
Claude Code reads in a rule, or splits C<--allowedTools> at.

=item *

It is not a word of the shell, a key of C<%SHELL_WORDS>.  The shell of the run
runs a builtin or a keyword such as C<eval> or C<source> in place of a file of
that name, and many of them run other commands.

=item *

The dependency names a package for this host, and the host has it installed.

=item *

It is an executable file on the C<PATH> of the run, as
L<App::Clod::Packages/program_file> finds it.

=item *

That file belongs to the package of the same dependency, as
L<App::Clod::Packages/owners> says.  So C<bash -c ...> as the test of
C<ffmpeg> gives no rule for C<bash>.

=back

The rule lets the run do whatever the program can do with any arguments.  The
package is one that the dependency names.  If the host lacked it, a person
confirmed it in the dialog of the dashboard before the hub installed it.  A
package that the host had before was confirmed by nobody, so a dependency
C<bash> with the test C<bash --version> gives C<Bash(bash:*)>.  That is no
more than the default C<allowed_tools> give, because they already let the run
run C<perl> and C<make> with any arguments.  A rule allows a command alone.
Claude Code checks each command of a pipe or a list of commands on its own.

For each program that fails a condition, the job notes which.  None without
C<system_packages>.  A declaration that cannot be read or resolved gives none,
and the job notes why.

Returns a list of Str, the names of the programs, or nothing.

    my @programs = App::Clod::Tasks::declared_programs( $job, $config, $tree );

=cut

our $BARE_NAME = qr{\A \w [\w.+-]* \z};

# The builtins and the keywords of bash, as its manual lists them, that are bare names.
our %SHELL_WORDS = map { $_ => 1 } qw{
  alias bg bind break builtin caller case cd command compgen complete compopt continue coproc declare dirs disown do done
  echo elif else enable esac eval exec exit export false fc fg fi for function getopts hash help history if in jobs kill
  let local logout mapfile popd printf pushd pwd read readarray readonly return select set shift shopt source suspend
  test then time times trap true type typeset ulimit umask unalias unset until wait while
};

sub declared_programs ( $job, $config, $tree ) {
    return if !$config->{system_packages};
    my $resolved = eval { resolved( $config, Dist::Conformance::Check::SystemPackages->declared("$tree"), { App::Clod::Packages::os_release() } ) };
    if ( !$resolved ) {
        log_note( $job, 'gives the run no rule for the programs of the system packages of the branch, because they cannot be read: ' . ( split m{\n}, $@ )[0] );
        return;
    }
    my $claude = claude($config);
    my @programs;
    for my $need ( grep { defined $_->{test} } @{ $resolved->{needs} } ) {
        my ($program) = Text::ParseWords::shellwords( $need->{test} );
        my $why = eval { program_refusal( $config->{system_packages}{packager}, $claude, $need, $program ) // q{} } // ( split m{\n}, $@ )[0];
        if ( $why eq q{} ) { push @programs, $program }
        else               { log_note( $job, "gives the run no rule for the program of the test of $need->{name}, because $why" ) }
    }
    return List::Util::uniq(@programs);
}

=func program_refusal

C<($packager, $claude, $need, $program)>.  Why C<$program>, the first word of
the C<test> of C<$need>, a need as L</resolved> gives it, gets no rule, as
L</declared_programs> lists the conditions.  Undef when it gets one.  Dies
when the packager cannot say.

Returns Str or undef: the reason, or undef when the program gets a rule.

    my $why = App::Clod::Tasks::program_refusal( $config->{system_packages}{packager}, $claude, $need, 'ffmpeg' );

=cut

sub program_refusal ( $packager, $claude, $need, $program ) {
    return 'its test names no program'                    if !defined $program;
    return "$program is not the bare name of a program"   if $program !~ $BARE_NAME;
    return "$program is a word of the shell"              if $SHELL_WORDS{$program};
    return "$need->{name} names no package for this host" if !defined $need->{package};
    return "$need->{package} is not installed"            if !App::Clod::Packages::installed( $packager, $need->{package} );
    my $file = App::Clod::Packages::program_file( $claude, $program ) // return "$program is no executable file on the PATH of the run";
    return "$file is not a file of the package $need->{package}" if List::Util::none { $_ eq $need->{package} } App::Clod::Packages::owners( $packager, $file );
    return;
}

=func declared_rules

C<($job, $gh, \@checkouts)>, the C<checkouts> of L</in_worktree>.  The rules
that the repositories of a run declare for it, for L</change_tools>.

A repository declares the programs in it that a run may run in F<clod.json> at
its top: C<run> is a list of paths relative to the top, such as
C<bin/provision>.  A path that ends in C</*> declares each file directly in
that directory.  The file is read from the default branch, after the fetch
that made the worktree, and never from the branch of the run.  So a declaration
takes effect when a person merges it, and a pull request cannot give its own
run a rule.

Each file gets C<Bash(DIR/PATH:*)>, where C<DIR> is the absolute path of its
worktree, and for the spoke of the run also C<Bash(PATH:*)>, the path that the
run calls from the top of its worktree.  A rule names one file, because a rule
that ends in C<*> also matches a path through C<..> to any other file.

A path gets no rule, and the job notes why, unless all of these hold:

=over

=item *

It matches C<$DECLARED_PATH>: names, each C<$DECLARED_NAME>, of letters, digits, C<_>, C<.>, C<+> and
C<->, joined by C</>, with no name C<.> or C<..>, none that begins with C<->,
and C<*> only as the last name after another.

=item *

On the default branch, it is an executable file, or a symbolic link whose
target is the name of another file in its directory.

=back

A F<clod.json> that cannot be read gives no rule, and the job notes why.  So
does a C<DIR> that a rule cannot hold, as C<$RULE_DIR> matches it.

What a rule allows is what is at that path in the worktree, which the run can
change, so a rule lets the run do no more than C<Bash(perl:*)> of the default
C<allowed_tools> already does.  It spares the run a refusal.

Returns a list of Str, the rules, each once.

    my @rules = App::Clod::Tasks::declared_rules( $job, $gh, $tools->{checkouts} );

=cut

our $DECLARED_NAME = qr{ (?! \.\.? (?! [^/] ) ) [\w.+] [\w.+-]* };
our $DECLARED_PATH = qr{\A $DECLARED_NAME (?: / $DECLARED_NAME )* (?: / \* )? \z};
our $RULE_DIR      = qr{\A / [\w.+/-]* \z};
our %EXECUTABLE    = ( 100755 => 'file', 120000 => 'link' );

sub declared_rules ( $job, $gh, $checkouts ) {
    my ( $own, @tools ) = @$checkouts;
    return List::Util::uniq( checkout_rules( $job, $gh, $own, 1 ), map { checkout_rules( $job, $gh, $_, 0 ) } @tools );
}

=func checkout_rules

C<($job, $gh, \%checkout, $own)>.  The rules of L</declared_rules> for one
checkout of L</in_worktree>.  C<$own> is true for the spoke of the run.

Returns a list of Str, the rules, or nothing.

    my @rules = App::Clod::Tasks::checkout_rules( $job, $gh, $checkout, 1 );

=cut

sub checkout_rules ( $job, $gh, $checkout, $own ) {
    my ( $repo, $spoke ) = @$checkout{qw{repo spoke}};
    my $dir   = $checkout->{dir}->to_abs->to_string;
    my @paths = eval { declared_paths( $job, $spoke, default_branch( $gh, $repo ), 'run' ) };
    if ( my $err = $@ ) {
        log_note( $job, "gives the run no rule from clod.json of $repo, because " . ( split m{\n}, $err )[0] );
        return;
    }
    return if !@paths;
    if ( $dir !~ $RULE_DIR ) {
        log_note( $job, "gives the run no rule for the absolute paths of $repo, because a rule cannot hold its directory $dir" );
        $dir = undef;
    }
    my @rules;
    for my $path (@paths) {
        push @rules, "Bash($path:*)"      if $own;
        push @rules, "Bash($dir/$path:*)" if defined $dir;
    }
    return @rules;
}

=func declared_paths

C<($job, $spoke, $branch, $key)>.  The paths of the files that F<clod.json> on
C<origin/$branch> of the spoke declares under C<$key>, C<run> or C<cleanup>, as
L</declared_rules> says.  The job notes each path that it leaves out, and why.
Empty when there is no F<clod.json>.  Dies when it cannot be read.

Returns a list of Str, the paths relative to the top of the repository.

    my @paths = App::Clod::Tasks::declared_paths( $job, $spoke, 'main', 'run' );

=cut

our %RULES_SCHEMA = ( type => 'object',                    properties => { map { $_ => { type => 'array', items => { type => 'string' } } } qw{run cleanup} } );
our %LEAVES_OUT   = ( run  => 'gives the run no rule for', cleanup    => 'runs no cleanup' );

sub declared_paths ( $job, $spoke, $branch, $key ) {
    my ($file) = grep { $_->{path} eq 'clod.json' } $spoke->files_at( $branch, 'clod.json' );
    return if !$file;
    my $declared = Mojo::JSON::decode_json( $spoke->blob( $file->{object} ) );
    my @errors   = JSON::Validator::Schema::Draft7->new( {%RULES_SCHEMA} )->validate($declared);
    die join( q{; }, @errors ) . "\n" if @errors;
    my @paths;
    for my $path ( @{ $declared->{$key} // [] } ) {
        if ( $path !~ $DECLARED_PATH ) {
            log_note( $job, "$LEAVES_OUT{$key} $path of clod.json, because it is not a plain path inside the repository" );
            next;
        }
        my $dir   = $path =~ s{/\*\z}{/}r;
        my @files = $dir eq $path ? grep { $_->{path} eq $path } $spoke->files_at( $branch, $path ) : $spoke->files_at( $branch, $dir );
        my @found = grep                 { runnable( $spoke, $_ ) } @files;
        log_note( $job, "$LEAVES_OUT{$key} $path of clod.json, because it names no executable file on $branch" ) if !@found;
        push @paths, map { $_->{path} } @found;
    }
    return @paths;
}

=func runnable

C<($spoke, \%file)>, a file of L<App::Clod::Spoke/files_at>.  True if it is an
executable file, or a symbolic link whose target is the name of another file in
its directory.

Returns Bool.

    my @found = grep { App::Clod::Tasks::runnable( $spoke, $_ ) } @files;

=cut

sub runnable ( $spoke, $file ) {
    my $kind = $EXECUTABLE{ $file->{mode} } // return 0;
    return 1 if $kind eq 'file';
    my $target = $spoke->blob( $file->{object} );
    return $target =~ $BARE_NAME && $target ne $file->{path} =~ s{\A.*/}{}r;
}

=func waits_for_packages

C<($lacks)>, from L</branch_packages>.  The part of the result of a job whose
branch needs packages that the host lacks: C<needs_packages>, and
C<packages>, C<sources> and C<needs>, as L</packages_install> and the
dashboard take them.

Returns a list of key and value pairs, for a hash: C<needs_packages> is 1,
and the others are an ArrayRef each.

    my %waits = App::Clod::Tasks::waits_for_packages($lacks);

=cut

sub waits_for_packages ($lacks) {
    return ( needs_packages => 1, packages => $lacks->{missing}, sources => $lacks->{sources}, needs => $lacks->{needs} );
}

=func packages_note

C<($lacks)>, from L</branch_packages>.  The paragraph for the pull request
that says what the host lacks, and what a person does next.

Returns Str, the paragraph.

    my $note = App::Clod::Tasks::packages_note($lacks);

=cut

sub packages_note ($lacks) {
    my @archives = map { $_->{name} } @{ $lacks->{sources} };
    return join q{ }, 'This pull request is a draft, because the change needs system packages that the host of the bot does not have:', join( q{, }, @{ $lacks->{missing} } ) . q{.},
      ( @archives ? 'An install also adds the apt archives ' . join( q{, }, @archives ) . q{.} : () ),
      'So the tests that call them failed here. A person must read the change to `metamerge.yml`, and then install the packages from the dashboard of the bot. Then the bot finishes the work here, and runs the tests again.';
}

=func spoke_fix

Works on a new branch in a clone of one spoke.  The spoke commits, and the
job pushes, opens the pull request, and assigns it to the L</reviewers> of the
requester.  If the spoke asks a question instead,
the job gives the origin to a person through C<hand_back>.  A job whose parent
asked a question, or waits for one, does not run the spoke, and waits too.
When C<created> is in its arguments, the hub made the repository for this
change, and the prompt says so.  If an earlier try kept its work because the
push failed, see L</push_or_keep>, the job pushes that work and opens the pull
request without running the spoke again.

If the branch declares system packages that the host lacks, as
L</branch_packages> finds them, the job does not fail.  It opens the pull
request as a draft, which says what is missing, and its result has what
L</waits_for_packages> gives.  The dashboard then offers to install the
packages and to resume the work, as L</packages_install> does with
C<resume>.

If the tests still fail on the perl of the floor after L</fix_run> gave the
run its second try, the job opens the pull request as a draft too.  Its body
says so, as L</floor_note> gives it.  The result has C<floor_tests>, what
L</floor_check> found, whenever the tests ran.

A run can commit and still say in C<blocked> that something kept it from
finishing.  Then the job pushes the commits and opens the pull request, and
its body says what the run said, as L</unfinished_note> gives it.  The result
has C<blocked> and C<denied>.  The work that the run did is on the branch,
where a person can read it and finish it.

L</harness_fix> gives two more arguments.  With C<patch>, the job stages
that patch in the clone and its index before the run, as
L<App::Clod::Spoke/apply_patch> does, so the run commits it with its own
changes, through the hooks that the patched clone has.  With C<title>, the
pull request has that title, in place of the one that the run gives.

Returns Bool, what C<finish> or C<fail> of L<Minion::Job> returns: true when Minion stored the new state of the job.  Returns nothing when the job retries instead, because claude was out of quota or another job held the lock.

    my $ok = App::Clod::Tasks::spoke_fix( $job, $config, { item => $item, repo => 'Owner/Name', instructions => $text } );

=cut

sub spoke_fix ( $job, $config, $args ) {
    my $item      = $args->{item};
    my $repo      = $args->{repo};
    my @prior     = parent_results($job);
    my ($waiting) = grep { $_->{question} || $_->{waiting} } @prior;
    return $job->finish( { repo => $repo, waiting => 1, summary => "Waits for the answer to the question from $waiting->{repo}." } ) if $waiting;

    my $gh     = github($config);
    my $base   = default_branch( $gh, $repo );
    my $branch = join q{-}, grep { $_ ne q{} } 'clod/' . $job->id, slug( $item->{title} );
    my $prior  = @prior ? join( "\n", 'Earlier spokes in this change:', map { "- $_->{repo}: " . ( $_->{branch} ? "branch $_->{branch}" : 'no change' ) . ( $_->{pr_url} ? ", $_->{pr_url}" : q{} ) . "\n  " . ( $_->{summary} // q{} ) } @prior ) : q{};

    my $kept = kept( $job, spoke( $config, $repo ) );
    return in_worktree(
        $job, $config, $repo,
        $kept ? { at => $kept->{sha}, onto => $branch } : { branch => $branch, base => $base, agent => 1, deps => 1 },
        sub ( $spoke, $tree, $tools ) {
            $spoke->apply_patch( $tree, $args->{patch} ) if !$kept && defined $args->{patch};
            my $work = $kept // fix_run( $job, $config, $gh, $args, $spoke, $tree, $tools, branch => $branch, base => $base, prior => $prior ) // return;
            log_note( $job, "pushes $work->{sha}, which an earlier try kept" ) if $kept;
            push_or_keep( $job, $spoke, $tree, $branch, $work );

            my $answer = $work->{answer};
            my $lacks  = branch_packages( $job, $config, $tree );
            my $failed = floor_failed($work);
            my $body   = join "\n\n", $answer->{summary} // q{}, 'For ' . origin_url( $config, $item ), ( map { "Follows $_->{pr_url}" } grep { $_->{pr_url} } @prior ), unfinished_note( $work, $job->id ), ( $failed ? floor_note( $failed, $job->id ) : () ), ( $lacks ? packages_note($lacks) : () );
            my $pull   = $gh->create_pull( $repo, { title => $args->{title} // ( $answer->{title} || $item->{title} ), head => $branch, base => $base, body => $body, ( $lacks || $failed ? ( draft => Mojo::JSON::true ) : () ) } );
            my @why    = ( ( $failed ? "the tests fail on $failed->{perl}" : () ), ( $lacks ? 'the host lacks ' . join( q{ }, @{ $lacks->{missing} } ) : () ) );
            log_note( $job, "opened $pull->{html_url}" . ( @why ? ' as a draft, because ' . join( ' and ', @why ) : q{} ) );
            assign_to( $job, $gh, $repo, $pull->{number}, reviewers( $config, $item->{requester} ) );
            return $job->finish( { repo => $repo, branch => $branch, pr => $pull->{number}, pr_url => $pull->{html_url}, summary => $answer->{summary}, commits => $work->{commits}, ( $work->{floor} ? ( floor_tests => $work->{floor} ) : () ), ( $lacks ? waits_for_packages($lacks) : () ), %{ $work->{refusals} // {} }, %{ $work->{usage} } } );
        }
    );
}

=func fix_run

C<($job, $config, $gh, $args, $spoke, $tree, $tools, %fix)>.  The claude run of
L</spoke_fix>, in C<$tree>, where C<%fix> has C<branch>, C<base> and C<prior>.
If the run asked a question, changed nothing, or failed, it finishes or fails
the job and returns undef.  If it committed, it returns the work for
L</push_or_keep>, with C<refusals>, as L</refusals> gives them.  Only the
commits that the run made count, by L<App::Clod::Spoke/unpublished>: a run
that checked out another branch of the spoke and committed nothing of its own
made no change.

A run that committed gets L</floor_check>: the job runs the tests on the perl
of the floor, and gives the run one more try when they fail.  The work then
has C<floor>, what the last test run found, and the answer, the commits, the
usage and C<refusals> of both runs.

A run that made no commit and was L</stopped> fails the job, as L</refused>
says, and first says why on the origin, as L</say_blocked> does.  That is a run that says in C<blocked> what kept it from finishing,
whether or not claude refused calls.  A run that made no commit, and says in
C<blocked> that it finished, finishes as C<no_change>, also when claude
refused some of its calls.  Its result keeps them in C<denied>.

Returns HashRef or undef: the work, or undef.

    my $work = App::Clod::Tasks::fix_run( $job, $config, $gh, $args, $spoke, $tree, $tools, branch => $branch, base => 'main', prior => q{} ) // return;

=cut

sub fix_run ( $job, $config, $gh, $args, $spoke, $tree, $tools, %fix ) {
    my ( $item, $repo ) = @$args{qw{item repo}};
    my @programs = declared_programs( $job, $config, $tree );
    my %run      = (
        dir    => $tree,
        deps   => $tools->{deps},
        prompt => prompt(
            fix     => repo => $repo, branch => $fix{branch}, origin => origin_url( $config, $item ), instructions => $args->{instructions}, created => $args->{created} ? prompt( 'fix-created', repo => $repo ) : q{}, prior => $fix{prior}, packages => packages_prompt( $config, @programs ), tools => $tools->{note}, scratch => prompt( scratch => dir => $tools->{scratch} ),
            context => context( $config, $gh, $item )
        ),
        tools    => change_tools( $config, [ declared_rules( $job, $gh, $tools->{checkouts} ) ], @programs ),
        add_dirs => [ $tools->{scratch}, @{ $tools->{add_dirs} } ],
        tmpdir   => $tools->{scratch},
        schema   => {
            type       => 'object',
            required   => [qw{title summary blocked}],
            properties => { title => { type => 'string' }, summary => { type => 'string' }, blocked => { type => 'string' }, question => { type => 'string' }, path => { type => 'string' } },
        },
    );
    my $outcome = run_claude( $job, $config, %run ) // return;
    my %usage   = usage_of($outcome);
    my $answer  = $outcome->{structured} // {};
    my $commits = $spoke->unpublished($tree);
    if ( !$outcome->{ok} && !$commits ) {
        $job->fail( { repo => $repo, error => "the run failed: $outcome->{stderr}", %usage } );
        return;
    }
    if ( !$commits && ( $answer->{question} // q{} ) ne q{} ) {
        my $asked = hand_back(
            $job, $config, $gh, $item, $answer->{path},
            "I need an answer before I can change $repo. I changed nothing.",
            $answer->{question}, ( $answer->{path} ? "This concerns `$answer->{path}` in $repo." : () ), how_to_resume($config),
        );
        $job->finish( { repo => $repo, question => $answer->{question}, summary => $answer->{question}, %$asked, %usage } );
        return;
    }
    if ( !$commits && stopped($outcome) ) {
        $job->fail( { repo => $repo, error => refused($outcome), %{ refusals($outcome) }, summary => $answer->{summary}, say_blocked( $job, $gh, $item, $repo, { answer => $answer, refusals => refusals($outcome) } ), %usage } );
        return;
    }
    if ( !$commits ) {
        $job->finish( { repo => $repo, no_change => 1, summary => $answer->{summary}, %{ refusals($outcome) }, %usage } );
        return;
    }
    my $checked = floor_check( $job, $config, $tree, $outcome, \%run ) // return;
    $outcome = $checked->{outcome};
    return {
        answer   => $outcome->{structured} // {},
        commits  => $spoke->unpublished($tree),
        usage    => { usage_of( @{ $checked->{outcomes} } ) },
        refusals => refusals($outcome),
        ( $checked->{tests} ? ( floor => $checked->{tests} ) : () ),
    };
}

our %REVIEW_SCHEMA = (
    type       => 'object',
    required   => [qw{event body comments}],
    properties => {
        event    => { type => 'string', enum => [qw{APPROVE REQUEST_CHANGES COMMENT}] },
        body     => { type => 'string' },
        comments => {
            type  => 'array',
            items => { type => 'object', required => [qw{path line body}], properties => { path => { type => 'string' }, line => { type => 'integer' }, body => { type => 'string' } } },
        },
    },
);

=func spoke_review

Reviews the pull request head and posts one review.  When the head is a
branch of the spoke itself, as L</pushable_pull> says, the run gets
L</test_tools>, so it can run the tests of the change.  A head in a fork is
code from outside the spoke, so that run gets C<read_tools> alone, and only
reads it.

Returns Bool, what C<finish> or C<fail> of L<Minion::Job> returns: true when Minion stored the new state of the job.  Returns nothing when the job retries instead, because claude was out of quota or another job held the lock.

    my $ok = App::Clod::Tasks::spoke_review( $job, $config, { item => $item, repo => 'Owner/Name', instructions => $text } );

=cut

sub spoke_review ( $job, $config, $args ) {
    my $item    = $args->{item};
    my $repo    = $args->{repo};
    my $gh      = github($config);
    my $pull    = $gh->pull( $repo, $item->{number} );
    my @related = map { local ($_) = $_; spoke( $config, $_ )->reference->to_string } @{ $args->{related} // [] };
    my $related = @{ $args->{related} // [] } ? "Triage says the change also concerns these spokes, checked out at their default branch: @{ $args->{related} }." : q{};
    my $tests   = pushable_pull( $pull, $repo );

    return in_worktree(
        $job, $config, $repo,
        { pull => $item->{number}, agent => 1, deps => $tests },
        sub ( $, $tree, $tools ) {
            my @programs = $tests ? declared_programs( $job, $config, $tree )                                                                              : ();
            my $run      = $tests ? prompt( 'review-tests', base => $pull->{base}{ref}, dir => $tools->{scratch}, programs => programs_prompt(@programs) ) : prompt('review-fork');
            my $outcome  = run_claude(
                $job, $config,
                dir             => $tree,
                deps            => $tools->{deps},
                prompt          => prompt( review => origin => origin_url( $config, $item ), base => $pull->{base}{ref}, run => $run, instructions => $args->{instructions}, related => $related, tools => $tools->{note}, context => context( $config, $gh, $item ) ),
                tools           => $tests ? test_tools( $config, [ declared_rules( $job, $gh, $tools->{checkouts} ) ], @programs ) : $config->{claude}{read_tools},
                permission_mode => 'default',
                add_dirs        => [ @related, ( $tests ? $tools->{scratch} : () ), @{ $tools->{add_dirs} } ],
                ( $tests ? ( tmpdir => $tools->{scratch} ) : () ),
                schema => \%REVIEW_SCHEMA,
            ) // return;
            my %usage  = usage_of($outcome);
            my $answer = $outcome->{structured};
            return $job->fail( { repo => $repo, error => "no review: $outcome->{stderr}", %usage } ) if !$outcome->{ok} || ref $answer ne 'HASH';

            my @comments = map { { path => $_->{path}, line => $_->{line}, side => 'RIGHT', body => $_->{body} } } @{ $answer->{comments} };
            my %review   = ( event => $answer->{event}, body => $answer->{body}, commit_id => $pull->{head}{sha} );

            # A line outside the diff makes GitHub refuse the whole review.
            my $posted = eval { $gh->review( $repo, $item->{number}, { %review, comments => \@comments } ) } // $gh->review(
                $repo,
                $item->{number},
                { %review, body => join( "\n\n", $answer->{body}, map { "`$_->{path}:$_->{line}`: $_->{body}" } @comments ) }
            );
            log_note( $job, "posted a $answer->{event} review" );
            return $job->finish( { repo => $repo, event => $answer->{event}, review_url => $posted->{html_url}, summary => $answer->{body}, %usage } );
        }
    );
}

=func pending_threads

C<($config, \@comments)>.  The review threads whose last message is from an
authorized user, each with C<id>, C<path>, C<line> and C<messages>.

Returns ArrayRef[HashRef], the threads, oldest first.

    my $threads = App::Clod::Tasks::pending_threads( $config, $gh->review_comments( 'Owner/Name', 12 ) );

=cut

# The review threads whose last word is not the bot's.
sub pending_threads ( $config, $comments ) {
    my %thread;
    for my $c ( sort { $a->{id} <=> $b->{id} } @$comments ) {
        my $root = $c->{in_reply_to_id} // $c->{id};
        push @{ $thread{$root} }, $c;
    }
    my @pending;
    for my $root ( sort { $a <=> $b } keys %thread ) {
        my @messages = @{ $thread{$root} };
        my $last     = $messages[-1];
        next if $last->{user}{login} eq $config->{bot};
        next if !authorized( $config, $last->{user}{login} );
        push @pending, { id => 0 + $root, path => $messages[0]{path}, line => $messages[0]{line} // $messages[0]{original_line}, messages => [ map { { by => $_->{user}{login}, body => $_->{body} } } @messages ] };
    }
    return \@pending;
}

=func pending_comments

C<($config, \@conversation)>.  The entries of a L</conversation> since the last
one of the bot, from authorized users, each with C<id>, C<by> and C<body>, and
C<review> for the body of a review.

Returns ArrayRef[HashRef], the entries, oldest first.

    my $comments = App::Clod::Tasks::pending_comments( $config, App::Clod::Tasks::conversation( $gh, $item ) );

=cut

sub pending_comments ( $config, $conversation ) {
    my @after;
    for my $c (@$conversation) {
        my $by = $c->{user}{login} // q{};
        if ( $by eq $config->{bot} ) { @after = (); next }
        push @after, { id => 0 + $c->{id}, by => $by, body => $c->{body} // q{}, $c->{review} ? ( review => 1 ) : () } if authorized( $config, $by );
    }
    return \@after;
}

=func pushable_pull

C<($pull, $repo)>.  True if the head of the pull request C<$pull> is a branch
of C<$repo>, whoever opened it, so that the bot can push to it.  A head in a
fork is not.

Returns Bool.

    my $pushable = App::Clod::Tasks::pushable_pull( $gh->pull( 'Owner/Name', 12 ), 'Owner/Name' );

=func own_pull

C<($config, $pull, $repo)>.  True if the pull request C<$pull> is the bot's
own, and L</pushable_pull>.

Returns Bool.

    my $own = App::Clod::Tasks::own_pull( $config, $gh->pull( 'Owner/Name', 12 ), 'Owner/Name' );

=cut

sub pushable_pull ( $pull, $repo ) {
    return ( $pull->{head}{repo}{full_name} // q{} ) eq $repo;
}

sub own_pull ( $config, $pull, $repo ) {
    return ( $pull->{user}{login} // q{} ) eq $config->{bot} && pushable_pull( $pull, $repo );
}

=func opener

C<($config, $pull, $repo)>.  Who opened the pull request C<$pull>, as a
prompt names them: C<this bot> for the bot's own, by L</own_pull>, and the
login of the author otherwise.

Returns Str.

    my $who = App::Clod::Tasks::opener( $config, $pull, 'Owner/Name' );

=cut

sub opener ( $config, $pull, $repo ) {
    return own_pull( $config, $pull, $repo ) ? 'this bot' : '@' . ( $pull->{user}{login} // 'someone' );
}

=func mention_of

C<($config)>.  The pattern of a mention of the bot, C<@> and its login, in any
case, as GitHub matches logins.  A longer login that begins with the login of
the bot does not match, and neither does an e-mail address.

Returns Regexp.

    my $asked = $comment->{body} =~ App::Clod::Tasks::mention_of($config);

=cut

sub mention_of ($config) {
    return qr{(?<![\w-])\@\Q$config->{bot}\E(?![\w-])}i;
}

=func pending

C<($config, $gh, $item, $pull)>.  What waits for an answer on the pull request
C<$item>: the L</pending_threads> and the L</pending_comments>, as two array
references.  C<$pull> is that pull request as GitHub gives it.

On a pull request that is not the bot's own, by L</own_pull>, people also talk
to its author, so only what asks the bot waits for it: a thread with a message
of the bot or one that matches L</mention_of>, and a comment that matches it.

Returns ArrayRef[HashRef] and ArrayRef[HashRef]: the threads, then the
comments.

    my ( $threads, $comments ) = App::Clod::Tasks::pending( $config, $gh, $item, $pull );

=cut

sub pending ( $config, $gh, $item, $pull ) {
    my $threads  = pending_threads( $config, $gh->review_comments( $item->@{qw(repo number)} ) );
    my $comments = pending_comments( $config, conversation( $gh, $item ) );
    return ( $threads, $comments ) if own_pull( $config, $pull, $item->{repo} );
    my $mention = mention_of($config);
    my @threads;
    for my $thread (@$threads) {
        push @threads, $thread if List::Util::any { $_->{by} eq $config->{bot} || ( $_->{body} // q{} ) =~ $mention } @{ $thread->{messages} };
    }
    return ( \@threads, [ grep { ( $_->{body} // q{} ) =~ $mention } @$comments ] );
}

# True if a verdict of sort_review answers, with something to post.
my sub answers ($said) {
    return ( $said->{verdict} // q{} ) eq 'answer' && ( $said->{body} // q{} ) ne q{};
}

=func sort_review

C<($job, $config, $item)>.  Sorts what waits for an answer on a pull request
that the bot can push to, by L</pushable_pull>, the L</pending> threads and comments, into questions and
requests for a change.  One claude run reads a detached clone of the branch
with C<read_tools>, so it cannot change it.  It gives each thread, and the
comments as one, a verdict:

=over 4

=item answer

The job posts the answer: in the thread, or as one comment for the comments.
The bot then has the last word there, so the thread is no longer pending.

=item change

A change in the pull request.  The job enqueues a C<spoke_address>, with the
C<instructions> of the run, which answers what is still pending.

=item elsewhere

A change that another spoke needs as well.  The job enqueues a C<triage> for
C<address_review>, which can plan work across spokes.

=back

A thread or the comments with no verdict, or an answer with no body, is a
change.  If some verdict is C<elsewhere>, the triage takes all that is left.
Its result has C<answered>, the ids of the threads it answered, C<comment_url>
when it answered the comments, and C<next>, the task and id of the job after
it, if there is one.

Returns Bool, what C<finish> or C<fail> of L<Minion::Job> returns: true when Minion stored the new state of the job.  Returns nothing when the job retries instead, because claude was out of quota or another job held the lock.

    my $ok = App::Clod::Tasks::sort_review( $job, $config, $item );

=cut

my %VERDICT = ( type => 'string', enum => [qw{answer change elsewhere}] );
my %SORTED  = (
    type       => 'object',
    required   => [qw{summary threads comments}],
    properties => {
        summary => { type => 'string' },
        threads => {
            type  => 'array',
            items => { type => 'object', required => [qw{id verdict}], properties => { id => { type => 'integer' }, verdict => \%VERDICT, body => { type => 'string' } } },
        },
        comments     => { type => 'object', required => ['verdict'], properties => { verdict => \%VERDICT, body => { type => 'string' } } },
        instructions => { type => 'string' },
    },
);

sub sort_review ( $job, $config, $item ) {
    my $repo = $item->{repo};
    my $gh   = github($config);
    my $pull = $gh->pull( $repo, $item->{number} );
    return $job->fail( { error => 'the pull request is from a fork, which the bot cannot push to' } ) if !pushable_pull( $pull, $repo );

    my ( $threads, $comments ) = pending( $config, $gh, $item, $pull );
    return $job->finish( { nothing => 1 } ) if !@$threads && !@$comments;

    my $branch = $pull->{head}{ref};
    return in_worktree(
        $job, $config, $repo,
        { detach => $branch, agent => 1 },
        sub ( $, $tree, $tools ) {
            my $outcome = run_claude(
                $job, $config,
                dir    => $tree,
                prompt => prompt(
                    sort    => repo => $repo,
                    branch  => $branch,
                    origin  => origin_url( $config, $item ),
                    opener  => opener( $config, $pull, $repo ),
                    tools   => $tools->{note},
                    history => context( $config, $gh, $item ),
                    context => Mojo::JSON::encode_json( { threads => $threads, comments => $comments } ),
                ),
                tools           => $config->{claude}{read_tools},
                permission_mode => 'default',
                add_dirs        => $tools->{add_dirs},
                schema          => \%SORTED,
            ) // return;
            my %usage  = usage_of($outcome);
            my $answer = $outcome->{structured};
            return $job->fail( { error => "no answer: $outcome->{stderr}", %usage } ) if ref $answer ne 'HASH';

            my %verdict = map { $_->{id} => $_ } grep { ref $_ eq 'HASH' } @{ $answer->{threads} // [] };
            my ( @answered, @left );
            for my $thread (@$threads) {
                my $said = $verdict{ $thread->{id} } // {};
                if ( answers($said) ) {
                    $gh->reply_review_comment( $repo, $item->{number}, $thread->{id}, $said->{body} );
                    push @answered, $thread->{id};
                }
                else { push @left, $said->{verdict} // 'change' }
            }
            my $said = ref $answer->{comments} eq 'HASH' ? $answer->{comments} : {};
            my $comment_url;
            if    ( @$comments && answers($said) ) { $comment_url = $gh->comment( $repo, $item->{number}, $said->{body} )->{html_url} }
            elsif (@$comments)                     { push @left, $said->{verdict} // 'change' }

            my %result = ( answered => \@answered, ( $comment_url ? ( comment_url => $comment_url ) : () ), summary => $answer->{summary}, %usage );
            return $job->finish( \%result ) if !@left;

            my %notes = ( origin => origin_of($item), sort_job => $job->id );
            my $task  = ( List::Util::any { $_ eq 'elsewhere' } @left ) ? 'triage' : 'spoke_address';
            my $args  = $task eq 'triage'                               ? $item    : { item => $item, repo => $repo, instructions => $answer->{instructions} // q{} };
            my $id    = $job->minion->enqueue( $task => [$args], { notes => { %notes, $task eq 'triage' ? ( kind => 'address_review' ) : ( repo => $repo ) } } );
            log_note( $job, "queued $task job $id for what is not answered on " . origin_of($item) );
            return $job->finish( { %result, next => { task => $task, id => $id } } );
        }
    );
}

=func spoke_address

Answers what authorized users said on a pull request that the bot can push to,
by L</pushable_pull>, since the bot last answered: the L</pending> review
threads and the plain comments and review bodies.  It pushes the
fixes, replies in each thread, and answers the plain comments in one comment.
When the run answers with a C<description>, the job puts it in the description
of the pull request, as L</describe> does, unless the host lacks a package.
The prompt also holds the whole conversation of the pull request, and the base
branch of the pull request, which a rebase that names no branch goes onto.  The
push is forced with a lease, so a rebase reaches the pull request.

If an earlier try kept its work because the push failed, see
L</push_or_keep>, the job pushes that work and replies without running the
spoke again.  It does so only if the head of the pull request is still the one
that the work started from.  If someone pushed to the branch since, a forced
push of the kept work would undo their commits, so the job drops it and runs
the spoke again.

If the branch declares system packages that the host lacks, as
L</branch_packages> finds them, the job makes the pull request a draft, says
in its comment what is missing, and its result has what
L</waits_for_packages> gives, as L</spoke_fix> does.  It does so also when
the run made no commit, and claude refused some of its calls or the run says
in C<blocked> what kept it from finishing, as L</address_run> says.  Then the
job posts no reply and no comment of the run, because they can say that a
change was made.  Its comment says only what the host lacks, and its result
has C<denied>, the refused calls, and C<blocked>, what the run said.  The job
asks L</branch_packages> once.  When L</address_run> asked already, the job
takes its answer.

If the tests still fail on the perl of the floor after L</address_run> gave
the run its second try, the job makes the pull request a draft, and its
comment says so, as L</floor_note> gives it.  The result has C<floor_tests>,
as in L</spoke_fix>.

A run that made no commit, and says in C<blocked> that it finished, goes on as
if claude had refused nothing: the replies, the draft state, and the comment.
Its result keeps the refused calls in C<denied>.  A run that made no commit
and says in C<blocked> what kept it from finishing fails the job, as
L</address_run> says, also when claude refused nothing, unless the host lacks
a package.  Then the only thing on the pull request is the comment of
L</say_blocked>, which says that the run made no commit and why.  A run that committed
and says in C<blocked> that something kept it from finishing pushes its
commits, and the comment of the job says what the run said, as
L</unfinished_note> gives it.

The job pushes no head that L</unpushable> refuses: one with no commit beyond
the base of the pull request, which would close the pull request, and one that
drops commits of the branch when the run says that it did not finish, which is
a rebase that stopped.  Then the job fails with the reason, and posts nothing.

With C<resume> in its arguments, L</packages_install> queued the job after it
installed those packages, or L</harness_fix> queued it for what the update of
the standards left for a person.  Then the job runs even when nothing waits for an
answer, posts the C<summary> of the run as its comment when there is no
comment to answer, and makes the pull request ready for review when the host
lacks nothing more.

Returns Bool, what C<finish> or C<fail> of L<Minion::Job> returns: true when Minion stored the new state of the job.  Returns nothing when the job retries instead, because claude was out of quota or another job held the lock.

    my $ok = App::Clod::Tasks::spoke_address( $job, $config, { item => $item, repo => 'Owner/Name', instructions => $text } );

=cut

sub spoke_address ( $job, $config, $args ) {
    my $item = $args->{item};
    my $repo = $args->{repo};
    my $gh   = github($config);
    my $pull = $gh->pull( $repo, $item->{number} );
    return $job->fail( { repo => $repo, error => 'the pull request is from a fork, which the bot cannot push to' } )
      if !pushable_pull( $pull, $repo );

    my ( $pending, $comments ) = pending( $config, $gh, $item, $pull );
    return $job->finish( { repo => $repo, nothing => 1 } ) if !@$pending && !@$comments && !$args->{resume};

    my $branch = $pull->{head}{ref};
    my $spoke  = spoke( $config, $repo );
    my $kept   = kept( $job, $spoke );
    if ( $kept && ( $kept->{onto} // q{} ) ne ( $pull->{head}{sha} // q{} ) ) {
        log_note( $job, "drops the work that an earlier try kept, because $branch moved since" );
        $spoke->git( q{-C}, $spoke->mirror->to_string, qw{update-ref -d}, kept_ref($job) );
        $job->note( kept => undef );
        undef $kept;
    }
    return in_worktree(
        $job, $config, $repo,
        $kept ? { at => $kept->{sha}, onto => $branch } : { existing => $branch, agent => 1, deps => 1 },
        sub ( $spoke, $tree, $tools ) {
            my $work = $kept // address_run( $job, $config, $gh, $args, $spoke, $tree, $tools, pull => $pull, pending => $pending, comments => $comments ) // return;
            log_note( $job, "pushes $work->{sha}, which an earlier try kept" ) if $kept;
            push_or_keep( $job, $spoke, $tree, $branch, $work )                if $work->{commits};

            my $answer = $work->{answer};
            my %open   = map { $_->{id} => 1 } @$pending;
            my @replied;
            my $held = $work->{lacks};
            for my $reply ( $held ? () : grep { $open{ $_->{id} } } @{ $answer->{replies} } ) {
                $gh->reply_review_comment( $repo, $item->{number}, $reply->@{qw(id body)} );
                push @replied, $reply->{id};
            }
            my $lacks  = exists $work->{lacks} ? $work->{lacks} : branch_packages( $job, $config, $tree );
            my $failed = floor_failed($work);
            draft_state( $job, $gh, $pull, $lacks || $failed ? 1 : 0 ) if $lacks || $failed || $args->{resume};
            my $said     = $held ? undef : @$comments ? $answer->{comment} : $args->{resume} ? $answer->{summary} : undef;
            my @said     = grep { ( $_ // q{} ) ne q{} } $said, $held ? undef : unfinished_note( $work, $job->id ), $failed ? floor_note( $failed, $job->id ) : undef, $lacks ? packages_note($lacks) : undef;
            my $answered = @said ? $gh->comment( $repo, $item->{number}, join "\n\n", @said )->{html_url} : undef;
            describe( $job, $config, $gh, $item, $pull, $answer->{description} ) if !$held;
            return $job->finish(
                { repo => $repo, branch => $branch, pr => $item->{number}, pr_url => $pull->{html_url}, commits => $work->{commits}, replied => \@replied, ( $answered ? ( comment_url => $answered ) : () ), summary => $answer->{summary}, ( $work->{floor} ? ( floor_tests => $work->{floor} ) : () ), ( $lacks ? waits_for_packages($lacks) : () ), %{ $work->{refusals} // {} }, %{ $work->{usage} } } );
        }
    );
}

=func describe

C<($job, $config, $gh, $item, $pull, $description)>.  Puts C<$description>,
the C<description> of the answer of L</address_run>, in place of the part of
the description of the pull request C<$item> that a run wrote.  C<$pull> is
that pull request as GitHub gave it before the run.  The rest is what
the hub wrote: it begins at the last paragraph that begins with C<For> and a
URL of C<github_web>, the line that L</spoke_fix> puts after the summary, and
it stays.  With no such paragraph, C<$description> is the whole description.
An empty or missing C<$description> leaves the description as it is.  So
does a pull request that is not the bot's own, by L</own_pull>, because its
author wrote all of the description.

The run cannot change the description itself, because it cannot act as the
bot on GitHub.  A failure goes to the log of the job and does not fail it, as
in L</draft_state>.

Returns nothing.

    App::Clod::Tasks::describe( $job, $config, $gh, $item, $pull, $answer->{description} );

=cut

sub describe ( $job, $config, $gh, $item, $pull, $description ) {
    return                                                                                                if ( $description // q{} ) eq q{};
    return log_note( $job, 'left the description alone, because the pull request is not the bot\'s own' ) if !own_pull( $config, $pull, $item->{repo} );
    my $body = $pull->{body} // q{};
    my $at   = rindex $body, "\n\nFor $config->{github_web}/";
    my $new  = $description . ( $at >= 0 ? substr $body, $at : q{} );
    my $done = eval { $gh->update_pull( $item->@{qw(repo number)}, { body => $new } ); 1 };
    return log_note( $job, 'changed the description of the pull request, as the run asked' ) if $done;
    return log_note( $job, 'could not change the description of the pull request: ' . ( split m{\n}, $@ )[0] );
}

=func draft_state

C<($job, $gh, $pull, $draft)>.  Makes the pull request C<$pull> a draft when
C<$draft> is true, and ready for review when it is false, if it is not that
already.  A failure goes to the log of the job and does not fail it, because
the work is pushed by then, and the comment of the job says what is missing.

Returns nothing.

    App::Clod::Tasks::draft_state( $job, $gh, $pull, 1 );

=cut

sub draft_state ( $job, $gh, $pull, $draft ) {
    return if ( $pull->{draft} ? 1 : 0 ) == ( $draft ? 1 : 0 );
    my $done = eval {
        if   ($draft) { $gh->mark_draft( $pull->{node_id} ) }
        else          { $gh->mark_ready( $pull->{node_id} ) }
        1;
    };
    return log_note( $job, $draft ? 'made the pull request a draft' : 'made the pull request ready for review' ) if $done;
    return log_note( $job, 'could not change whether the pull request is a draft: ' . ( split m{\n}, $@ )[0] );
}

=func address_run

C<($job, $config, $gh, $args, $spoke, $tree, $tools, %address)>.  The claude
run of L</spoke_address>, in C<$tree>, where C<%address> has C<pull>,
C<pending> and C<comments>.  If the run failed, it fails the job and returns
undef.  Otherwise it returns the work for L</push_or_keep>, with C<onto>, the
head of the pull request that the run started from.  A run that committed
gets L</floor_check>, as in L</fix_run>, and the work has C<floor>.  If the
run committed, and L</unpushable> refuses its head after that, it fails the
job with the reason and returns undef.

The work has C<refusals>, as L</refusals> gives them.  A run can commit
nothing while claude refused some of its calls, or while it says in
C<blocked> what kept it from finishing.  Then this asks L</branch_packages>
what the host lacks, and the work has its answer in C<lacks>, also when it is
undef.  A missing package can be the cause, because a program that the host
does not have gets no rule, and the run cannot run it.  If the host lacks a
package, the job notes it, and what claude refused and the run said.  If the
host lacks nothing, and the run was L</stopped>, it comments on the pull
request as L</say_blocked> does, fails the job, as L</refused> says, and
returns undef.  If the run says that it finished, the
work goes on as if claude had refused nothing.  A run that made no commit,
with nothing refused and nothing in C<blocked>, does not ask here.

Returns HashRef or undef: the work, or undef.

    my $work = App::Clod::Tasks::address_run( $job, $config, $gh, $args, $spoke, $tree, $tools, pull => $pull, pending => $pending, comments => $comments ) // return;

=cut

sub address_run ( $job, $config, $gh, $args, $spoke, $tree, $tools, %address ) {
    my ( $item, $repo ) = @$args{qw{item repo}};
    my $pull     = $address{pull};
    my $branch   = $pull->{head}{ref};
    my @programs = declared_programs( $job, $config, $tree );
    my %run      = (
        dir    => $tree,
        deps   => $tools->{deps},
        prompt => prompt(
            address      => repo => $repo,
            branch       => $branch,
            base         => $pull->{base}{ref},
            origin       => origin_url( $config, $item ),
            opener       => opener( $config, $pull, $repo ),
            describe     => own_pull( $config, $pull, $repo ) ? prompt('describe') : q{},
            instructions => $args->{instructions},
            packages     => packages_prompt( $config, @programs ),
            tools        => $tools->{note},
            scratch      => prompt( scratch => dir => $tools->{scratch} ),
            history      => context( $config, $gh, $item ),
            context      => Mojo::JSON::encode_json( { threads => $address{pending}, comments => $address{comments} } ),
        ),
        tools    => change_tools( $config, [ declared_rules( $job, $gh, $tools->{checkouts} ) ], @programs ),
        add_dirs => [ $tools->{scratch}, @{ $tools->{add_dirs} } ],
        tmpdir   => $tools->{scratch},
        schema   => {
            type       => 'object',
            required   => [qw{summary blocked replies}],
            properties => {
                summary     => { type => 'string' },
                blocked     => { type => 'string' },
                replies     => { type => 'array', items => { type => 'object', required => [qw{id body}], properties => { id => { type => 'integer' }, body => { type => 'string' } } } },
                comment     => { type => 'string' },
                description => { type => 'string' },
            },
        },
    );
    my $outcome = run_claude( $job, $config, %run ) // return;
    if ( ref $outcome->{structured} ne 'HASH' ) {
        $job->fail( { repo => $repo, error => "the run failed: $outcome->{stderr}", usage_of($outcome) } );
        return;
    }
    my $commits = $spoke->commits_since( $tree, "origin/$branch" );
    my $checked = { outcome => $outcome, outcomes => [$outcome] };
    if ($commits) {
        $checked = floor_check( $job, $config, $tree, $outcome, \%run ) // return;
        $commits = $spoke->commits_since( $tree, "origin/$branch" );
    }
    $outcome = $checked->{outcome};
    my %usage  = usage_of( @{ $checked->{outcomes} } );
    my $answer = $outcome->{structured};

    my %work = ( answer => $answer, commits => $commits, usage => \%usage, onto => $pull->{head}{sha}, refusals => refusals($outcome), ( $checked->{tests} ? ( floor => $checked->{tests} ) : () ) );
    if ( my $wrong = $commits && unpushable( $spoke, $tree, $pull, $outcome ) ) {
        $job->fail( { repo => $repo, error => $wrong, %{ refusals($outcome) }, summary => $answer->{summary}, %usage } );
        return;
    }

    return \%work if $commits || ( !@{ $outcome->{denied} // [] } && !stopped($outcome) );

    # Before the replies, which can say that a change was made.
    my $lacks = $work{lacks} = branch_packages( $job, $config, $tree );
    log_note( $job, 'waits for ' . join( q{ }, @{ $lacks->{missing} } ) . ", which the branch declares and the host lacks.\n" . refused($outcome) ) if $lacks;
    if ( !$lacks && stopped($outcome) ) {
        $job->fail( { repo => $repo, error => refused($outcome), %{ refusals($outcome) }, summary => $answer->{summary}, say_blocked( $job, $gh, $item, $repo, \%work ), %usage } );
        return;
    }
    return \%work;
}

=func unpushable

C<($spoke, $tree, $pull, $outcome)>.  Why the hub must not push the worktree
C<$tree> of an answer to a review to the branch of the pull request C<$pull>,
or undef when it may.  The hub must not push a head that has no commit beyond
C<origin/> the base of the pull request, because GitHub closes a pull request
whose branch has no commit of its own.  It must not push a head that drops
commits of the branch either, when the run was L</stopped>: that is a rebase
that the run did not finish, and the push would take the rest of the pull
request away.  A rewrite that the run finished, and new commits on a run that
was stopped, may be pushed.

Returns Str or undef: the reason, or undef.

    my $wrong = App::Clod::Tasks::unpushable( $spoke, $tree, $pull, $outcome );

=cut

sub unpushable ( $spoke, $tree, $pull, $outcome ) {
    my ( $base, $branch ) = ( $pull->{base}{ref}, $pull->{head}{ref} );
    my $head = $spoke->head($tree);
    return "the run left $head, with no commit beyond origin/$base, and a push of it would close the pull request, so the hub did not push it"
      if !$spoke->commits_since( $tree, "origin/$base" );
    return if !stopped($outcome);
    my $dropped = $spoke->commits_dropped( $tree, "origin/$branch" ) || return;
    my $commits = $dropped == 1 ? '1 commit' : "$dropped commits";
    return "the run did not finish, and its head $head drops $commits of origin/$branch, so the hub did not push it";
}

=func blocked

C<($outcome)>.  What the answer of a fix run or of an answer to a review says
in C<blocked>: what kept the run from finishing, such as a refused call, and
what it kept the run from doing.  An empty string when C<blocked> is empty, which
means that the run finished its work, also when claude refused some of its
calls.  Undef when the answer has no C<blocked>, because claude did not keep
to the schema.

Returns Str or undef.

    my $why = App::Clod::Tasks::blocked($outcome) // q{};

=cut

sub blocked ($outcome) {
    my $answer = $outcome->{structured};
    my $said   = ref $answer eq 'HASH' ? $answer->{blocked} : undef;
    return if !defined $said;
    return $said =~ m{\S} ? $said : q{};
}

=func stopped

C<($outcome)>.  True when the run says in C<blocked> that something kept it
from finishing, such as a refused call or a fetch that failed.  This does not
depend on whether claude refused calls.  A run can be refused one call and get
the same thing with other calls.  Then it leaves C<blocked> empty, and this is
false.

An answer that has no C<blocked> at all counts as stopped when claude refused
a call, and as not stopped when claude refused nothing.  Before C<blocked>
existed, each refused call stopped a run that made no commit, and this keeps
that for a claude that does not keep to the schema.

Returns Bool.

    my $stopped = App::Clod::Tasks::stopped($outcome);

=cut

sub stopped ($outcome) {
    my $why = blocked($outcome);
    return $why ne q{} if defined $why;
    return @{ $outcome->{denied} // [] } ? 1 : 0;
}

=func refusals

C<($outcome)>.  The part of the result of a job that says what claude refused,
as a hash reference: C<denied>, the refused calls, and C<retried>, the
refused calls that a later call got past, when there are any, and C<blocked>,
what the run says kept it from finishing, when it says something.  A job that
finished keeps them too, so that a person can see them.  Only C<denied>
counts as a refusal elsewhere: C<retried> points to a race, a fault of the
host or a hook, and not to the permissions.  See
L<App::Clod::Claude/retried>.

Returns HashRef, with only the keys that have something.

    my $refusals = App::Clod::Tasks::refusals($outcome);

=cut

sub refusals ($outcome) {
    my $why = blocked($outcome) // q{};
    return { ( map { @{ $outcome->{$_} // [] } ? ( $_ => $outcome->{$_} ) : () } qw{denied retried} ), ( $why ne q{} ? ( blocked => $why ) : () ) };
}

=func refused

C<($outcome)>.  The error of a run that made no commit and was L</stopped>.
It names each refused call, when claude refused some, and what the run says
in C<blocked>, when it says something.  A run that made no commit and was not
stopped changed nothing on purpose, and is not an error.

Returns Str, the error.

    my $error = App::Clod::Tasks::refused($outcome);

=cut

sub refused ($outcome) {
    my $why    = blocked($outcome) // q{};
    my @denied = @{ $outcome->{denied} // [] };
    my @calls  = @denied ? ( ', and claude refused these calls, which nobody can approve in -p:', map { "\n  $_" } @denied ) : ();
    return join q{}, 'the run made no commit', @calls, ( $why ne q{} ? "\nThe run says: $why" : () );
}

=func unfinished_note

C<(\%work, $job_id)>.  The paragraph for the pull request when the run
committed, but says in C<blocked> that something kept it from finishing.  It
says what the run said.  When claude refused calls, it counts them by tool and
names the job, whose result and evidence hold the calls; the calls themselves
stay off the forge, because a command can name a host or a path.  An empty
list when the run says that nothing kept it from finishing.

Returns Str, the paragraph, or an empty list.

    my @notes = App::Clod::Tasks::unfinished_note( $work, $job->id );

=cut

sub unfinished_note ( $work, $job_id ) {
    my $refusals = $work->{refusals}    // {};
    my $why      = $refusals->{blocked} // return;
    return join q{ }, "The run did not finish this change. It says: $why", denied_note( $refusals, $job_id ), 'A person must finish the change, or ask the bot here to finish it.';
}

=func denied_note

C<(\%refusals, $job_id)>.  The sentence of L</unfinished_note> and
L</say_blocked> that counts the calls that claude refused, by tool, and names
the job, whose result and evidence hold the calls.  C<\%refusals> is what
L</refusals> gives.  The calls themselves stay off the forge, because a
command can name a host or a path.

Returns Str, the sentence, or an empty list when claude refused nothing.

    my @sentence = App::Clod::Tasks::denied_note( $work->{refusals}, $job->id );

=cut

sub denied_note ( $refusals, $job_id ) {
    my @denied = @{ $refusals->{denied} // [] } or return;
    my %by_tool;
    $by_tool{ $_ =~ s/\(.*//sr }++ for @denied;
    my $tools = join q{, }, map { "$_ $by_tool{$_}" } sort keys %by_tool;
    my $calls = @denied == 1 ? 'one call' : scalar(@denied) . ' calls';
    return "Claude refused $calls of the run ($tools). Job $job_id keeps them, on the dashboard and in `clod evidence $job_id`.";
}

=func say_blocked

C<($job, $gh, $item, $repo, \%work)>.  Comments on the origin C<$item> when
the run in C<$repo> made no commit and was L</stopped>, just before the job
fails.  The comment says that the run made no commit, then what the run says
in C<blocked>, as L</denied_note> counts the refused calls, then the
C<summary> of the run, which holds what it found.  C<\%work> has C<refusals>,
as L</refusals> gives them, and C<answer>, the answer of the run.  Without
it, the reason is only in the result of the failed job, where the person who
asked does not look.

The comment cannot say that a change was made, so it is safe where a reply
of the run is not.  If GitHub refuses the comment, the job notes it, and it
still fails with the reason.

Returns a list for the result of the job: C<comment_url> and the URL of the
comment, or nothing when GitHub refused it.

    $job->fail( { error => refused($outcome), App::Clod::Tasks::say_blocked( $job, $gh, $item, $repo, $work ) } );

=cut

sub say_blocked ( $job, $gh, $item, $repo, $work ) {
    my $refusals = $work->{refusals}                    // {};
    my $summary  = ( $work->{answer} // {} )->{summary} // q{};
    my $first    = join q{ },   "The run in $repo made no commit, so it changed nothing.", ( defined $refusals->{blocked} ? "It says: $refusals->{blocked}" : () ), denied_note( $refusals, $job->id ), 'A person must finish the change, or ask the bot here to finish it.';
    my $body     = join "\n\n", $first, ( $summary ne q{} ? ( 'The summary of the run:', $summary ) : () );
    my $said     = eval { $gh->comment( $item->@{qw(repo number)}, $body ) };
    return ( $said->{html_url} ? ( comment_url => $said->{html_url} ) : () ) if $said;
    log_note( $job, 'could not say on ' . origin_of($item) . ' why the run made no commit: ' . ( split m{\n}, $@ )[0] );
    return;
}

=func reply

Answers a mention on an issue, or on a pull request from a fork.  If the
person asked for a change, it also enqueues triage for a fix.  The bot cannot
push to the branch of a fork, so the fix is a pull request of its own.  A
mention on a pull request that the bot can push to, by L</pushable_pull>, goes
to L</sort_review>.

Returns Bool, what C<finish> or C<fail> of L<Minion::Job> returns: true when Minion stored the new state of the job.  Returns nothing when the job retries instead, because claude was out of quota or another job held the lock.

    my $ok = App::Clod::Tasks::reply( $job, $config, $item );

=cut

sub reply ( $job, $config, $item ) {
    my $gh = github($config);
    my ( $hub, $ref ) = prepare_hub( $config, $gh, spokes( $job->minion, $config ), $item->{repo} );
    my $outcome = run_claude(
        $job, $config,
        dir             => $hub,
        prompt          => prompt( reply => requester => $item->{requester}, origin => origin_url( $config, $item ), context => context( $config, $gh, $item ) ),
        tools           => $config->{claude}{read_tools},
        permission_mode => 'default',
        add_dirs        => [ map { "$_" } values %$ref ],
        schema          => { type => 'object', required => [qw{action body}], properties => { action => { type => 'string', enum => [qw{reply fix}] }, body => { type => 'string' } } },
    ) // return;
    my %usage  = usage_of($outcome);
    my $answer = $outcome->{structured};
    return $job->fail( { error => "no answer: $outcome->{stderr}", %usage } ) if ref $answer ne 'HASH';

    $gh->comment( $item->@{qw(repo number)}, $answer->{body} );
    my %result = ( action => $answer->{action}, summary => $answer->{body}, %usage );
    if ( $answer->{action} eq 'fix' ) {
        my %next = ( %$item, kind => 'fix' );
        $result{triage_job} = $job->minion->enqueue( triage => [ \%next ], { notes => { origin => origin_of( \%next ), kind => $next{kind} } } );
    }
    return $job->finish( \%result );
}

=func report

Comments on the origin with every pull request of the change, and links the
pull requests to each other.  It runs even if a spoke failed.  If a spoke asked
a question and none opened a pull request, the question is the last word, and
it posts nothing.  An answer on a pull request, C<address_review>, that touched no
other spoke posts nothing either, because that pull request is the origin and
the answer is already on it.

Returns Bool, what C<finish> or C<fail> of L<Minion::Job> returns: true when Minion stored the new state of the job.

    my $ok = App::Clod::Tasks::report( $job, $config, { item => $item } );

=cut

sub report ( $job, $config, $args ) {
    my $item    = $args->{item};
    my $gh      = github($config);
    my @results = parent_results($job);
    my @done    = grep { $_->{pr_url} } @results;
    my $asked   = grep { $_->{question} || $_->{waiting} } @results;
    my $total   = scalar @{ $job->info->{parents} // [] };
    return $job->finish( { prs => [], of => $total, waiting => 1 } ) if $asked && !@done;
    my @elsewhere = grep { $_->{repo} ne $item->{repo} || ( $_->{pr} // 0 ) != $item->{number} } @done;
    return $job->finish( { prs => [ map { $_->{pr_url} } @done ], of => $total, quiet => 1 } ) if $item->{kind} eq 'address_review' && !@elsewhere;

    my @lines = map { "- $_->{repo}: $_->{pr_url}" } @done;
    my $rest  = $asked         ? 'the rest wait for the answer to the question above'                                     : 'see the jobs for the rest';
    my $note  = @done < $total ? sprintf( "\n\n%d of %d spokes opened a pull request; %s.", scalar @done, $total, $rest ) : q{};
    $gh->comment( $item->@{qw(repo number)}, @lines ? join( "\n", 'The change is in these pull requests:', @lines ) . $note : "No pull request came of this.$note" );

    if ( @done > 1 ) {
        for my $pr (@done) {
            my $pull     = $gh->pull( $pr->@{qw(repo pr)} );
            my @siblings = map { "- $_->{pr_url}" } grep { $_->{pr_url} ne $pr->{pr_url} } @done;
            $gh->update_pull( $pr->@{qw(repo pr)}, { body => join( "\n", $pull->{body} // q{}, q{}, 'Merge together with:', @siblings ) } );
        }
    }
    return $job->finish( { prs => [ map { $_->{pr_url} } @done ], of => $total } );
}

=func hand_back

C<($job, $config, $gh, $item, $path, @paragraphs)>.  Gives the origin to a
person, assigns it to them, and removes the bot.  Then it posts the paragraphs
as one comment that mentions that person and every team that owns C<$path>.

The person is the author of a pull request, unless that is the bot.  Otherwise
it is the requester on a pull request.  On an issue, it is the first user who
owns C<$path> in CODEOWNERS, then the repository owner if that owner is a user,
then the requester.

Returns C<{person, assigned, teams}>.  C<assigned> is false when GitHub dropped
the assignment.  It drops it without an error for a user who cannot be
assigned, and the mention still reaches that user.

    my $asked = App::Clod::Tasks::hand_back( $job, $config, $gh, $item, 'lib/Foo.pm', 'I changed nothing.', $question );

=cut

sub hand_back ( $job, $config, $gh, $item, $path, @paragraphs ) {
    my ( $repo, $number ) = @{$item}{qw{repo number}};
    my $owners = [];
    if ( ( $path // q{} ) ne q{} ) {
        my ($text) = grep { defined } map { local ($_) = $_; $gh->file( $repo, $_ ) } @App::Clod::CodeOwners::LOCATIONS;
        $owners = App::Clod::CodeOwners::owners( App::Clod::CodeOwners::parse($text), $path ) if defined $text;
    }
    my @teams = grep { index( $_, q{/} ) >= 0 } @$owners;

    my $person;
    if ( $item->{is_pr} ) {
        my $author = $gh->pull( $repo, $number )->{user}{login} // q{};
        $person = $author ne q{} && $author ne $config->{bot} ? $author : $item->{requester};
    }
    ($person) = grep { index( $_, q{/} ) < 0 } @$owners if !$person;
    if ( !$person ) {
        my $info = $gh->repo($repo);
        $person = $info->{owner}{type} eq 'User' ? $info->{owner}{login} : $item->{requester};
    }

    my $assigned = assigned( $gh->assign( $repo, $number, $person ), $person );
    $gh->unassign( $repo, $number, $config->{bot} );
    $gh->comment( $repo, $number, join( q{ }, map { "\@$_" } $person, @teams ) . q{: } . join( "\n\n", @paragraphs ) );
    log_note( $job, "gave $repo#$number to $person" . ( $assigned ? q{} : ', but GitHub did not assign them; the mention still reaches them' ) );
    return { person => $person, assigned => $assigned ? 1 : 0, teams => \@teams };
}

=func how_to_resume

C<($config)>.  The paragraph that tells a person how to give the work back to
the bot.

Returns Str, the paragraph.

    my $how = App::Clod::Tasks::how_to_resume($config);

=cut

sub how_to_resume ($config) {
    return "When you have answered, mention \@$config->{bot} here or assign this to \@$config->{bot} again, and the work starts over.";
}

=func kickback

Gives the origin back to a person, through C<hand_back>, when triage answered
C<upstream> or C<clarify>.  For C<upstream> it explains why the fix is
upstream, and how to fix it there by hand.  For C<clarify> it asks the
question.

Returns Bool, what C<finish> or C<fail> of L<Minion::Job> returns: true when Minion stored the new state of the job.

    my $ok = App::Clod::Tasks::kickback( $job, $config, { item => $item, triage => $answer } );

=cut

sub kickback ( $job, $config, $args ) {
    my ( $item, $triage ) = @{$args}{qw{item triage}};
    my $gh = github($config);

    if ( $triage->{scope} eq 'clarify' ) {
        my $q     = $triage->{question};
        my $asked = hand_back(
            $job, $config, $gh, $item, $q->{path},
            'I need an answer before I can plan this. I changed nothing.',
            $q->{text}, ( $q->{path} ? "This concerns `$q->{path}`." : () ), how_to_resume($config),
        );
        return $job->finish( { %$asked, scope => 'clarify', question => $q->{text}, summary => $q->{text} } );
    }

    my $up    = $triage->{upstream};
    my $asked = hand_back(
        $job, $config, $gh, $item, $up->{path},
        "triage found that the best fix for this is upstream, in $up->{project}, which we do not own. I changed nothing.",
        $up->{explanation}, ( $up->{path} ? "The affected path here is `$up->{path}`." : () ), "Why not here: $triage->{reason}",
        "To fix it there, run claude yourself in a clone of $up->{project}, with perl-slop:pull-requests, and open the pull request. Then mention \@$config->{bot} here with a link to it, so that this issue records it.",
    );
    return $job->finish( { %$asked, scope => 'upstream', project => $up->{project}, summary => $up->{explanation} } );
}

=func create_repo

Makes one repository that triage planned, as the bot, and is a parent of the
first spoke job of the change.  Its arguments are C<item>, and C<org>,
C<name>, C<description>, C<module>, C<private> and C<asked_by> from the entry
of C<new_repos>.

First it asks L</refusal> whether it may.  If not, it makes nothing and gives
the origin to a person through C<hand_back>, with the reason.  Its result then
has C<question>, so the spoke jobs after it wait, as they do after a spoke
that asked.

Otherwise it makes a public repository with C<auto_init>, opens its
L</release_issue>, and comments on the origin with both.  It notes C<created>
as soon as GitHub has made the repository, and C<release_issue> as soon as
the issue is open, so a retry after a failure later on makes neither again.
Its result has C<created>, C<created_at>, C<repo_url> and C<release_url>, and
from then on the repository is a spoke, see L</made_repos>.

If GitHub refuses to make the repository, for example because a private
repository that the bot cannot see has the name, the job fails with GitHub's
reason, and the spoke jobs after it wait for a person.

Returns Bool, what C<finish> or C<fail> of L<Minion::Job> returns: true when Minion stored the new state of the job.

    my $ok = App::Clod::Tasks::create_repo( $job, $config, { item => $item, org => 'Owner', name => 'Foo-Bar', description => 'Does foo', asked_by => 'someone' } );

=cut

sub create_repo ( $job, $config, $args ) {
    my ( $item, $org, $name ) = @{$args}{qw{item org name}};
    my $repo = "$org/$name";
    my $gh   = github($config);
    my $made = $job->info->{notes}{created};
    if ( !$made ) {
        if ( my $why = refusal( $job, $config, $gh, $args ) ) {
            log_note( $job, "did not make $repo: $why" );
            my $asked = hand_back(
                $job, $config, $gh, $item, undef,
                "I did not make the repository $repo, because $why. I changed nothing.",
                'Say which repository the work belongs in, or ask for one with another name.',
                how_to_resume($config),
            );
            return $job->finish( { repo => $repo, refused => $why, question => $why, summary => "Did not make $repo: $why.", %$asked } );
        }
        my $new = $gh->create_org_repo( $org, { name => $name, description => $args->{description}, visibility => 'public', auto_init => Mojo::JSON::true } );
        $made = { url => $new->{html_url}, at => time };
        $job->note( created => $made );
        log_note( $job, "made $repo" );
    }
    my $release = $job->info->{notes}{release_issue};
    if ( !$release ) {
        $release = release_issue( $config, $gh, $args );
        $job->note( release_issue => $release );
        log_note( $job, "opened $release->{url} for $release->{assignee}" . ( $release->{assigned} ? q{} : ', but GitHub did not assign them' ) );
    }
    $gh->comment(
        $item->@{qw(repo number)},
        join "\n\n", "I made the repository $repo for this: $made->{url}",
        "The work on it follows, in a pull request there. Its first release is $release->{url}, for $release->{assignee}."
    );
    return $job->finish( { repo => $repo, created => 1, created_at => $made->{at}, repo_url => $made->{url}, release_url => $release->{url}, summary => "Made $repo: $args->{description}" } );
}

=func refusal

C<($job, $config, $gh, \%args)>.  Why the C<create_repo> job must not make its
repository, or undef when it may.  This is the guard of the hub, whatever
triage said: the repository must not be asked for as private, the
C<create_repos> must be true and the organization in C<spoke_orgs>, the name
must be L<App::Clod::Triage/repo_name>, the origin must have made no
repository so far, counted by L</made_for>, and the repository must not
exist.  The bot never takes over a repository that it did
not make, even one of the same organization: it was not asked to change that
one.  Why it makes no private repository is in L<App::Clod/CAVEATS>.

Returns Str or undef: the reason, or undef.

    my $why = App::Clod::Tasks::refusal( $job, $config, $gh, $args );

=cut

sub refusal ( $job, $config, $gh, $args ) {
    my ( $org, $name ) = @{$args}{qw{org name}};
    return 'it is to be private, and I make public repositories only: a bot that serves public and private repositories at once can leak what is in one into the other' if $args->{private};
    return "the configuration does not let me make repositories in $org"                                                                                                if !$config->{create_repos} || !List::Util::any { $_ eq $org } @{ $config->{spoke_orgs} };
    return 'its name does not fit the rule for a new repository'                                                                                                        if !App::Clod::Triage::repo_name($name);
    my $made = made_for( $job->minion, origin_of( $args->{item} ), $job->id );
    return 'this request has made a repository already, and I make one per request'             if $made;
    return "$org/$name exists already, and I do not take over a repository that I did not make" if $gh->repo_exists("$org/$name");
    return;
}

=func release_issue

C<($config, $gh, \%args)>.  Opens the issue "Release I<Module>" in the new
repository, where the module is L<App::Clod::Triage/module_of> the arguments,
and assigns it to C<asked_by>, the person who asked for the repository.  The
assignment puts it in that person's notifications, and the body mentions them
as well, for the case that GitHub drops the assignment.  Returns C<{url,
number, module, assignee, assigned}>.

The module is the one that triage named, else the one that the name of the
repository gives.  The issue is opened before the spoke run, so a module name
that the run settles on later does not change it.

Returns HashRef, as above.

    my $release = App::Clod::Tasks::release_issue( $config, $gh, $args );

=cut

sub release_issue ( $config, $gh, $args ) {
    my $item   = $args->{item};
    my $repo   = "$args->{org}/$args->{name}";
    my $module = App::Clod::Triage::module_of($args);
    my $who    = $args->{asked_by};
    my $body   = join "\n\n",
      "\@$who: I made $repo at your request, on " . origin_url( $config, $item ) . ": $args->{description}",
      "It is to hold $module. The work on it comes in pull requests here. The first release of $module is yours to make, once they have merged.";
    my $issue = $gh->create_issue( $repo, { title => "Release $module", body => $body, assignees => [$who] } );
    return { url => $issue->{html_url}, number => $issue->{number}, module => $module, assignee => $who, assigned => assigned( $issue, $who ) ? 1 : 0 };
}

=func assigned

C<($issue, $login)>.  True when the issue, as GitHub returned it, is assigned
to the login.  GitHub drops an assignee who cannot be assigned without an
error, so this is how to tell.

Returns Bool.

    my $assigned = App::Clod::Tasks::assigned( $issue, 'someone' );

=cut

sub assigned ( $issue, $login ) {
    return List::Util::any { ( $_->{login} // q{} ) eq $login } @{ $issue->{assignees} // [] };
}

=func file_issues

Files the follow-up issues that triage planned, as the bot.  Its arguments are
C<item>, and C<issues>, the entries of C<follow_ups>, each with C<repo>,
C<title>, C<body> and C<asked_by>.  Its parents are the C<create_repo> jobs of
the change, if there are any; if one of them refused, it files nothing and
waits, as a spoke does after a question.

First it asks L</filing_refusal> whether it may.  If not, it files nothing and
gives the origin to a person through C<hand_back>, with the reason.
Otherwise it opens each issue in its repository, assigned to C<asked_by>, and
comments on the origin with a link to each.  It notes each issue in C<filed>
as soon as it is open, so a retry after a failure later on files none twice.
Its result has C<filed>, each a C<{repo, title, url, number, assignee,
assigned}>, and C<issues>, their URLs.

Returns Bool, what C<finish> or C<fail> of L<Minion::Job> returns: true when Minion stored the new state of the job.

    my $ok = App::Clod::Tasks::file_issues( $job, $config, { item => $item, issues => \@issues } );

=cut

sub file_issues ( $job, $config, $args ) {
    my $item      = $args->{item};
    my @issues    = @{ $args->{issues} };
    my ($waiting) = grep { $_->{question} || $_->{waiting} } parent_results($job);
    return $job->finish( { waiting => 1, summary => "Waits for the answer about $waiting->{repo}." } ) if $waiting;

    my $gh    = github($config);
    my $filed = $job->info->{notes}{filed} // {};
    if ( !%$filed && ( my $why = filing_refusal( $job, $config, $item, \@issues ) ) ) {
        log_note( $job, "filed no follow-up issue: $why" );
        my $asked = hand_back( $job, $config, $gh, $item, undef, "I filed none of the follow-up issues, because $why. I changed nothing.", how_to_resume($config) );
        return $job->finish( { refused => $why, question => $why, summary => "Filed no follow-up issue: $why.", %$asked } );
    }
    for my $n ( 0 .. $#issues ) {
        next if $filed->{$n};
        my $want  = $issues[$n];
        my $who   = $want->{asked_by};
        my $body  = join "\n\n", $want->{body}, "\@$who asked for this on " . origin_url( $config, $item ) . q{.};
        my $issue = $gh->create_issue( $want->{repo}, { title => $want->{title}, body => $body, assignees => [$who] } );
        $filed->{$n} = { repo => $want->{repo}, title => $want->{title}, url => $issue->{html_url}, number => $issue->{number}, assignee => $who, assigned => assigned( $issue, $who ) ? 1 : 0 };
        $job->note( filed => $filed );
        log_note( $job, "filed $issue->{html_url} for $who" );
    }
    my @done = map { $filed->{$_} } 0 .. $#issues;
    $gh->comment( $item->@{qw(repo number)}, join "\n", 'I filed these follow-up issues:', map { "- $_->{repo}: $_->{url} ($_->{title})" } @done );
    return $job->finish( { filed => \@done, issues => [ map { $_->{url} } @done ], summary => 'Filed ' . scalar(@done) . ' follow-up issue(s).' } );
}

=func filing_refusal

C<($job, $config, $item, \@issues)>.  Why the C<file_issues> job must not file its
issues, or undef when it may.  This is the guard of the hub, whatever triage
said: the origin must have filed no more than C<follow_up_max> follow-up
issues with these, counted by L</filed_for>, and each repository must be a
spoke, which a repository that this change made is by now.

Returns Str or undef: the reason, or undef.

    my $why = App::Clod::Tasks::filing_refusal( $job, $config, $item, \@issues );

=cut

sub filing_refusal ( $job, $config, $item, $issues ) {
    my $filed = filed_for( $job->minion, origin_of($item), $job->id );
    return "this request has filed $filed already, and the configuration allows $config->{follow_up_max} in all" if $filed + @$issues > $config->{follow_up_max};
    my @strangers = grep { local ($_) = $_; !is_spoke( $job->minion, $config, $_ ) } List::Util::uniq( map { $_->{repo} } @$issues );
    return "@strangers is not a spoke" if @strangers;
    return;
}

=func harness_scan

Hourly.  Runs L<App::Clod::Harness> over every spoke and checks the
marketplace pin.  The result of each spoke has its flavor, whether the spoke
chose it, and its checks, and for a spoke that fails a check, C<fix_pr>, the
URL of the pull request of an earlier L</harness_fix> that is still open.
A spoke that is not a Perl distribution, as L<App::Clod::Harness/unchecked>
decides, has C<unchecked>, the reason, and no checks, so the page asks for
no fix of it.
C<checks> names every check of any spoke, sorted, for the columns of the page.  The clones of the standards are in
C<conformance_cache>, out of the reach of the agent.

With C<system_packages> in the configuration, C<system_packages> of the result
has the declaration of each spoke, as
L<Dist::Conformance::Check::SystemPackages/declared> reads it, and
C<system_package_errors> the error of each spoke whose declaration is not
valid.  The declaration comes from the default branch, as the checks do, and
never from a branch that the bot pushed, so that what the Install packages
button installs is what a person merged.  It is read before the checks, so a
spoke whose checks fail to run still has it.  A branch of the bot can declare
packages too: see L</branch_packages>.  What it declares is installed only
when a person confirms it for that pull request.

Returns Bool, what C<finish> or C<fail> of L<Minion::Job> returns: true when Minion stored the new state of the job.

    my $ok = App::Clod::Tasks::harness_scan( $job, $config );

=cut

sub harness_scan ( $job, $config ) {
    prune_history( $job->minion, q{harness_scan} );
    my $gh       = github($config);
    my $settings = $config->{harness};

    my %options = ( cache => $config->{conformance_cache} );
    $options{source} = App::Clod::Harness::standards( $settings, %options );

    my ( %repos, %errors, %checks, %packages, %package_errors );
    for my $repo ( @{ spokes( $job->minion, $config ) } ) {
        my $ok = eval {
            my $branch   = default_branch( $gh, $repo );
            my $snapshot = App::Clod::Harness::snapshot( $gh->tree( $repo, $branch ), sub ($path) { $gh->file( $repo, $path, $branch ) } );
            if ( $config->{system_packages} ) {
                my $declared = eval { Dist::Conformance::Check::SystemPackages->declared($snapshot) };
                if   ($declared) { $packages{$repo}       = $declared }
                else             { $package_errors{$repo} = $@ =~ s{\s+\z}{}r }
            }
            my $unchecked = App::Clod::Harness::unchecked( $snapshot, $settings );
            my $result    = defined $unchecked ? { unchecked => $unchecked, checks => [] } : App::Clod::Harness::check( $snapshot, $settings, %options );
            $checks{ $_->{check} } = 1 for @{ $result->{checks} };
            $repos{$repo} = { branch => $branch, %$result };
            if ( List::Util::any { $_->{status} eq 'fail' } @{ $result->{checks} } ) {
                my $open = open_harness_pull( $config, $gh, $repo );
                $repos{$repo}{fix_pr} = $open->{html_url} if $open;
            }
            1;
        };
        $errors{$repo} = $@ if !$ok;
    }
    my $marketplace = App::Clod::Harness::marketplace_check(
        $gh->file( $settings->{plugin_repo},      '.claude-plugin/plugin.json' ),
        $gh->file( $settings->{marketplace_repo}, '.claude-plugin/marketplace.json' ),
        $settings->{plugin},
    );
    my %declared = $config->{system_packages} ? ( system_packages => \%packages, system_package_errors => \%package_errors ) : ();
    return $job->finish( { checked_at => time, repos => \%repos, errors => \%errors, marketplace => $marketplace, checks => [ sort keys %checks ], %declared } );
}

=func harness_fix

C<($job, $config, $args)>, where C<$args> has C<repo>, C<checks>, the failing
checks of the last harness scan, each with C<check> and C<detail>, and C<by>,
who pressed the button.  The issue and the pull request go to L</reviewers> of
C<by>.
Brings the spoke to the harness standards, from the dashboard.  It files an
issue that names the failing checks, and runs the update of
L<App::Clod::Harness/update> on a new branch.  If that changes a file, it
commits, through the hooks of the spoke, with what the spoke needs installed,
as L</prerequisites_env> does.  Then it pushes, and opens a pull request that
closes the issue.  The pull request and the issue say what is left for a
person.  If the update changes nothing, it says so on the issue.

Before the update, it asks L<App::Clod::Harness/dropped> what the files of the
checks chose otherwise than the standards.  For each check whose files the
update then changed, the pull request, or the comment when the hooks refuse
the commit, shows that as YAML for F<.conformance.yml>, as
L</harness_dropped> writes it, and the result has it in C<dropped>.  A check
that writes a whole file, such as C<DistIni>, leaves nothing for a person, so
without this a choice of the repository would go with the drift, and only the
diff would show it.  When that adopt dies, the job notes why and goes on.

The update itself needs no claude run.  What it leaves for a person, its
C<manual> results, are mostly critic and tidy standards that the code does
not meet yet, and a claude run does them, with instructions from
F<share/prompts/harness.md>, which L</harness_run> queues.

The update can also change the critic profile of the spoke and add a policy
that the code breaks.  When it stages no Perl file, the hooks run perlcritic
on nothing and let the commit through, and nothing says so until a later
commit touches that code.  So before the commit, L</critic_flagged> runs
perlcritic over the code with the new profile and with the old one, and each
policy that only the new one finds broken, with the files that break it, is
When the update writes a F<.perltidyrc>, L</tidied> tidies every Perl file with
it, and the commit holds those files too, in the result as C<tidied>.  So the
first later commit that touches one of them holds its change and no reformat.

left for a person too, and in the result as C<critic>.  One claude run gets
both:

=over 4

=item * After the pull request, a L</spoke_address> with C<resume> works on
its branch.

=item * When the update changes no file, a L</spoke_fix> on the issue opens
its own pull request.

=item * When the hooks of the spoke refuse the commit, as they do once the
update adds a critic policy that the code breaks, the job pushes nothing.  A
L</spoke_fix> on the issue gets the staged changes as a C<patch>, and the
output of the hook in its instructions, so the run makes the code pass and
commits the update with its fixes, through the same hooks.  The issue says
what the hook said, and the result has it in C<refused>.

=back

The pull request that such a L</spoke_fix> opens has the title of the one
that this job opens, so that L</open_harness_pull> finds it.  The result has
C<next>, the task and id of the run.  When nothing is left for a person and
the commit goes through, there is no run.

If the bot already has such a pull request open, the job does nothing, so a
second press of the button cannot make a second one.  The issue is in the
notes of the job, so a retry does not file it again.  If the bot already has
such an issue open, for example because its pull request was closed without a
merge, the job takes that issue and comments on it with the checks that fail
now, and files no second one.

It works with the umask C<0027>, so that the agent can change no file of the
worktree, nor a file that the update writes.  The commit runs the hooks of the
worktree as the worker, and L<App::Clod::Spoke/commit> refuses hooks that the
agent could change.  The hooks, perltidy and perlcritic get no C<PERL5LIB> and
no C<PATH> that the agent can write, as L</prerequisites_env> says.

Returns Bool, what C<finish> of L<Minion::Job> returns.  Returns nothing when
another job holds the lock of the branch, and the job retries.  Dies with the
error of the work in the worktree, such as a push or a call to GitHub that
failed, after it set the umask back.

    my $ok = App::Clod::Tasks::harness_fix( $job, $config, { repo => 'Owner/Name', checks => \@failing, by => 'someone' } );

=cut

my $HARNESS_TITLE  = 'Meet the harness standards';
my $LEFT_TO_CLAUDE = 'A claude run of the bot now works on what is left for a person.';

# Makes the directory $dir mode 0750 when it is not there, and returns why
# another account could change it, as App::Clod::Spoke::exposed does.
my sub worker_dir ($dir) {
    Mojo::File->new($dir)->make_path( { mode => oct '0750' } );
    return App::Clod::Spoke::exposed( Mojo::File->new($dir)->realpath->to_string );
}

=func spoke_deps

C<($job, $config, $tree)>.  Installs what the spoke in C<$tree> needs to build
and to run into C<harness_lib>, as L<App::Clod::Deps/install_needed> does, and
returns that lib.  What is missing is what a claude run cannot load, with
C<agent_lib> and then C<harness_lib> on its C<PERL5LIB>.  So C<harness_lib>
gets a module that only C<local_lib> of the worker has.  The job notes what it installed, and an install that fails,
and the lib is still returned with what it has.  It makes C<harness_lib> mode
0750, whatever the umask of the caller, and in a workspace with the setgid bit
the lib gets the group of the agent.  So the run can read the lib, and the
agent cannot write it.  These are CPAN modules only.  The system packages of
a spoke go through L</packages_install>, which a person confirms.

Returns Str or nothing: C<harness_lib>, or nothing when F<clod.conf> names
none.  Dies before it installs anything when the agent could change the lib, as
L<App::Clod::Spoke/exposed> says, because the worker runs what is in it.  A lib
that already exists keeps its mode, because the agent could have put a file in
it while it could write it.

    my $lib = App::Clod::Tasks::spoke_deps( $job, $config, $tree );

=cut

sub spoke_deps ( $job, $config, $tree ) {
    my $own = $config->{harness_lib} // return;
    my $why = worker_dir($own);
    die "Nothing is installed into $own, because $why\n" if defined $why;
    my @installed = eval {
        App::Clod::Deps::install_needed( $own, $tree, grep { defined } $config->{agent_lib} );
    };
    log_note( $job, 'could not install the prerequisites of the spoke into the harness lib: ' . ( split m{\n}, $@ )[0] ) if $@;
    log_note( $job, "installed @installed into the harness lib" )                                                        if @installed;
    return $own;
}

=func prepare_floor_perl

C<($job, $config, $tree)>.  The perl of the floor of the spoke in C<$tree>,
as L<App::Clod::Deps/perl_floor> reads it, in C<perlbrew_root>.  It builds the perl
when the root has none, as L<App::Clod::Deps/build_perl> does, and installs
into it what the spoke needs, as L<App::Clod::Deps/install_floor> does with
C<agent_lib> and C<harness_lib>, after L</spoke_deps>.  The job notes what it
installed, and an install that fails, and the perl is still returned with
what it has.  It makes C<perlbrew_root> mode 0750, as L</spoke_deps> makes
its lib, so the run can read the perls and the agent cannot write them.

Returns HashRef or nothing: C<root>, the perlbrew root, and C<perl>, the name
of the perl in it, such as C<perl-5.40.5>.  Nothing when F<clod.conf> names
no root, when the spoke names no floor, and when the floor is of the series
of the perl of the worker, which the C<PATH> of the run has already.  Dies
before it builds anything when the agent could change the root, as
L<App::Clod::Spoke/exposed> says, because the worker runs what is in it, and as
L<App::Clod::Deps/build_perl> dies.

    my $floor = App::Clod::Tasks::prepare_floor_perl( $job, $config, $tree );

=cut

sub prepare_floor_perl ( $job, $config, $tree ) {
    my $root  = $config->{perlbrew_root}             // return;
    my $floor = App::Clod::Deps::perl_floor("$tree") // return;
    my $why   = worker_dir($root);
    die "No perl is built in $root, because $why\n" if defined $why;
    my $perl      = App::Clod::Deps::build_perl( $root, $floor ) // return;
    my @installed = eval {
        App::Clod::Deps::install_floor( $root, $perl, $tree, grep { defined } @$config{qw{agent_lib harness_lib}} );
    };
    log_note( $job, "could not install the prerequisites of the spoke into $perl: " . ( split m{\n}, $@ )[0] ) if $@;
    log_note( $job, "installed @installed into $perl" )                                                        if @installed;
    return { root => $root, perl => $perl };
}

=func floor_check

C<($job, $config, $tree, $outcome, \%run)>.  What a run that committed in
C<$tree> gets after it ends, when its C<$outcome>, from L</run_claude>, has a
C<floor>.  The job runs the tests of the spoke on that perl, as
L</floor_tests> does.  If they fail, it gives the agent one more claude run,
with C<%run>, the arguments of the first run, and a prompt that is the first
prompt and F<share/prompts/floor-failed.md>, which holds the end of what the
tests printed.  When prove did not get to the end of the tests, and did not
time out, the fault is in the perl and not in the change.  Then the run gets
no second try, and the job goes on with what the tests found.  The second run
is a new session, because
L<App::Clod::Claude> cannot resume one, so it gets the whole task again.
Then the job runs the tests again.

The prompt of a run tells the agent to test with that perl, see
F<share/prompts/floor-perl.md>, and an agent often does not.  So the bot runs
the tests itself, and a failure reaches the pull request, as
L</floor_note> says, also when the agent says that the tests pass.

Returns HashRef or undef.  The hash has C<outcome>, C<outcomes> and, when the
tests ran, C<tests>, what the last L</floor_tests> found.  C<outcomes> holds
each outcome of a run, for L</usage_of>.  C<outcome> is the first outcome when
there was one run.  After two runs, it is the second outcome, with the answer
of the second run, or of the first when the second gave none, and the
C<denied> and C<retried> of both runs, for L</refusals>.  Undef when the second
run will retry the job, as L</run_claude> says, so the caller returns at once.

    my $checked = App::Clod::Tasks::floor_check( $job, $config, $tree, $outcome, \%run ) // return;

=cut

sub floor_check ( $job, $config, $tree, $first, $run ) {
    my $floor = $first->{floor} // return { outcome => $first, outcomes => [$first] };
    my ( $tests, $output ) = floor_tests( $job, $floor, $tree, $run->{tmpdir} );
    return { outcome => $first, outcomes => [$first], ( $tests ? ( tests => $tests ) : () ) } if !$tests || $tests->{passed} || !( $tests->{ran} || $tests->{timed_out} );
    my $failing  = @{ $tests->{failing} } ? join( "\n", map { "- $_" } @{ $tests->{failing} } ) : 'prove names no test that fails.';
    my $again    = run_claude( $job, $config, %$run, prompt => join "\n\n", $run->{prompt}, prompt( 'floor-failed', perl => $floor->{perl}, failing => $failing, output => $output ) ) // return;
    my ($retest) = floor_tests( $job, $again->{floor} // $floor, $tree, $run->{tmpdir} );
    my %both     = ( %$again, structured => ref $again->{structured} eq 'HASH' ? $again->{structured} : $first->{structured} );
    for my $key (qw{denied retried}) {
        $both{$key} = [ map { @{ $_->{$key} // [] } } $first, $again ];
    }
    return { outcome => \%both, outcomes => [ $first, $again ], ( $retest ? ( tests => $retest ) : () ) };
}

=func floor_tests

C<($job, $floor, $tree, $tmpdir)>.  Runs C<prove -lr t> in C<$tree> with the
perl of the C<floor> of an outcome of L</run_claude>, as the account that
claude runs as, as L<App::Clod::Claude/as_account_output> does.  The command
gets the C<PERL5LIB> and the C<PATH> that the run got, from the
L<App::Clod::Claude> of the run, and C<$tmpdir> as its C<TMPDIR>, as the run
did.  It stops after C<$FLOOR_TEST_SECONDS>.  The job notes whether the tests
passed, and the ends of what a failing run printed.

The tests are code that the agent wrote.  So they run as the agent, never as
the worker, as L<App::Clod::Spoke/THE AGENT ACCOUNT> says.  Without
L<App::Clod::Claude/run_as>, the worker is the agent, and the same command
runs as the worker.

A tree with no directory F<t> has no tests, and nothing runs.  The agent
checks for it, because the worker may not be able to read the clone.

Returns a list: a HashRef and a Str, or nothing when the tree has no F<t>.
The hash has C<perl>, the name of the perl, C<passed>, a Bool, C<ran>, true
when prove got to the end of the tests and printed its line C<Result:>,
C<failing>, each test file that prove names as failing, and C<timed_out>, a
Bool.  A perl that cannot load prove, or a module that prove needs, gives
C<ran> false.  The
string is the ends of what prove printed, as L<App::Clod::Claude/ends> keeps
them.

    my ( $tests, $output ) = App::Clod::Tasks::floor_tests( $job, $floor, $tree, $scratch );

=cut

our $FLOOR_TEST_SECONDS = 1_800;

my $FLOOR_OUTPUT_END = 2000;

sub floor_tests ( $job, $floor, $tree, $tmpdir ) {
    my $claude = $floor->{claude};
    my $perl   = $floor->{perl};
    if ( !$claude->as_account_output( "$tree", 60, qw{/usr/bin/test -d t} )->{ok} ) {
        log_note( $job, "runs no tests on $perl, because the spoke has no directory t" );
        return;
    }
    my $bin     = "$floor->{root}/perls/$perl/bin";
    my @tmp     = defined $tmpdir ? ( '/usr/bin/env', "TMPDIR=$tmpdir" ) : ();
    my $ran     = $claude->as_account_output( "$tree", $FLOOR_TEST_SECONDS, @tmp, "$bin/perl", "$bin/prove", qw{-lr t} );
    my $output  = App::Clod::Claude::ends( $ran->{output}, $FLOOR_OUTPUT_END );
    my @failing = List::Util::uniq( grep { m{\A [\w./-]+ \z} } $ran->{output} =~ m{^ (\S+) \h+ \(Wstat: }mg );
    my %tests   = ( perl => $perl, passed => $ran->{ok}, ran => $ran->{output} =~ m{^Result:\ }m ? 1 : 0, failing => \@failing, timed_out => $ran->{timed_out} );
    if    ( $ran->{ok} )                         { log_note( $job, "the tests pass on $perl, the perl of the floor of the spoke" ) }
    elsif ( !$tests{ran} && !$ran->{timed_out} ) { log_note( $job, "could not run the tests on $perl, the perl of the floor of the spoke:\n$output" ) }
    elsif ( $ran->{timed_out} )                  { log_note( $job, "the tests on $perl, the perl of the floor of the spoke, did not end in $FLOOR_TEST_SECONDS seconds:\n$output" ) }
    else                                         { log_note( $job, "the tests fail on $perl, the perl of the floor of the spoke: " . ( @failing ? "@failing" : 'prove names no test file' ) . "\n$output" ) }
    return ( \%tests, $output );
}

=func floor_failed

C<(\%work)>.  What the tests found on the perl of the floor, as
L</floor_check> gives it in the C<floor> of C<%work>, when they failed.

Returns HashRef or undef: the C<floor> of the work, or undef when the tests
passed or did not run.

    my $failed = App::Clod::Tasks::floor_failed($work);

=cut

sub floor_failed ($work) {
    my $tests = $work->{floor};
    return $tests && !$tests->{passed} ? $tests : undef;
}

=func floor_note

C<(\%tests, $job_id)>, as L</floor_failed> gives them.  The paragraph for the
pull request when its tests still fail on the perl of the floor, or when
prove could not run them there.  It says that the pull request is a draft,
names that perl, says what the bot ran, and names each test that fails.  What the tests printed stays in the notes of
the job, because it can name a path of the host.

Returns Str, the paragraph.

    my $note = App::Clod::Tasks::floor_note( $failed, $job->id );

=cut

sub floor_note ( $tests, $job_id ) {
    my $perl    = "$tests->{perl}, the perl of the floor of this distribution";
    my $ran     = 'The bot ran `prove -lr t` with that perl after the run committed';
    my $printed = "Job $job_id notes what the tests printed.";
    return join q{ }, "This pull request is a draft, because the bot could not run its tests on $perl.", "$ran, and prove did not get to the end of the tests.", $printed
      if !$tests->{ran} && !$tests->{timed_out};
    my @failing = @{ $tests->{failing} // [] };
    my $which =
        $tests->{timed_out} ? "The test run did not end in $FLOOR_TEST_SECONDS seconds. $printed"
      : @failing            ? 'These tests fail: ' . files_named(@failing) . q{.}
      :                       "prove names no test that fails. $printed";
    return join q{ }, "This pull request is a draft, because its tests fail on $perl.", "$ran, and then gave the run one more try to fix the tests.", $which;
}

=func prerequisites_env

C<($job, $config, $tree)>.  Installs what the spoke in C<$tree> needs into
C<harness_lib>, as L</spoke_deps> does, and returns the
C<PERL5LIB> and C<PATH> that the hooks of the spoke need: those of the worker,
then C<agent_lib>, then C<harness_lib>, each that exists.  So a commit of
the bot runs the tests of a spoke whose modules the bot does not have, and its
perlcritic finds the policies that the standards name, as in a claude run.
The hooks run with what there is after an install that fails.  With neither
lib, it installs nothing and returns nothing.

The hooks, perltidy and perlcritic run as the worker with these paths.  So it
dies before it installs anything when the agent could change C<agent_lib>, and
L</spoke_deps> dies when it could change C<harness_lib>, as
L<App::Clod::Spoke/exposed> says.  It never gives the worker C<agent_own_lib>,
because every claude run can change what is in it.

Returns a list of key and value pairs, for C<%ENV>: C<PERL5LIB> and C<PATH>,
each a Str.  The list is empty with neither lib.

    my %env = App::Clod::Tasks::prerequisites_env( $job, $config, $tree );

=cut

sub prerequisites_env ( $job, $config, $tree ) {
    my @libs = grep { defined && -d } $config->{agent_lib};
    for my $lib (@libs) {
        my $why = App::Clod::Spoke::exposed( Mojo::File->new($lib)->realpath->to_string ) // next;
        die "The harness commit runs nothing from $lib, because $why\n";
    }
    push @libs, spoke_deps( $job, $config, $tree );
    return if !@libs;
    return (
        PERL5LIB => join( q{:}, grep { $_ ne q{} } $ENV{PERL5LIB} // q{}, map { "$_/lib/perl5" } @libs ),
        PATH     => join( q{:}, grep { $_ ne q{} } $ENV{PATH}     // q{}, map { "$_/bin" } @libs ),
    );
}

=func open_harness_pull

C<($config, $gh, $repo)>.  The open pull request of the bot in C<$repo> that a
L</harness_fix> opened, or undef.

Returns HashRef or undef: the pull request as GitHub gives it, or undef.

    my $open = App::Clod::Tasks::open_harness_pull( $config, $gh, 'Owner/Name' );

=cut

sub open_harness_pull ( $config, $gh, $repo ) {
    my ($open) = grep { $_->{title} eq $HARNESS_TITLE && ( $_->{user}{login} // q{} ) eq $config->{bot} } @{ $gh->open_pulls($repo) };
    return $open;
}

=func open_harness_issue

C<($config, $gh, $repo)>.  The open issue of the bot in C<$repo> that a
L</harness_fix> filed, or undef.

Returns HashRef or undef: the issue as GitHub gives it, or undef.

    my $found = App::Clod::Tasks::open_harness_issue( $config, $gh, 'Owner/Name' );

=cut

sub open_harness_issue ( $config, $gh, $repo ) {
    my ($open) = grep { $_->{title} eq $HARNESS_TITLE && ( $_->{user}{login} // q{} ) eq $config->{bot} } @{ $gh->open_issues_by( $repo, $config->{bot} ) };
    return $open;
}

sub harness_fix ( $job, $config, $args ) {
    my $repo = $args->{repo};
    my $gh   = github($config);
    my $open = open_harness_pull( $config, $gh, $repo );
    return $job->finish( { repo => $repo, pr_url => $open->{html_url}, open_already => 1 } ) if $open;

    my @failing = map { "- `$_->{check}`: " . ( $_->{detail} // q{} ) } @{ $args->{checks} // [] };
    my $issue   = $job->info->{notes}{issue} // do {
        my $found = open_harness_issue( $config, $gh, $repo );
        $gh->comment( $repo, $found->{number}, join( "\n", 'Asked for again on the dashboard of the bot.  The harness scan now finds that this repository fails these checks:', q{}, @failing ) ) if $found;
        my $made = $found // $gh->create_issue( $repo, { title => $HARNESS_TITLE, body => join( "\n", 'The harness scan finds that this repository fails these checks:', q{}, @failing, q{}, 'Asked for on the dashboard of the bot.' ), assignees => [ reviewers( $config, $args->{by} ) ] } );
        my %made = ( number => $made->{number}, url => $made->{html_url} );
        $job->note( issue => \%made );
        \%made;
    };

    my $issue_item = { repo => $repo, number => $issue->{number}, kind => 'fix', requester => $args->{by}, title => $HARNESS_TITLE };
    my $base       = default_branch( $gh, $repo );
    my $branch     = 'clod/' . $job->id . '-harness';

    # A named sub, rather than one inline in the call, keeps the indentation of the block.
    my $update = sub {    ## no critic (Subroutines::ProhibitSingleUseLexicalSubs)
        in_worktree(
            $job, $config, $repo,
            { branch => $branch, base => $base },
            sub ( $spoke, $tree, $ ) {
                my $dropped = eval { App::Clod::Harness::dropped( $tree, $config->{harness}, cache => $config->{conformance_cache} ) };
                log_note( $job, 'could not find what the update drops: ' . ( split m{\n}, $@ )[0] ) if !$dropped;
                my $results = App::Clod::Harness::update( $tree, $config->{harness}, cache => $config->{conformance_cache} );
                my %changed = map { $_->{check} => 1 } grep              { @{ $_->{changes} } } @$results;
                my %kept    = map { $_          => $dropped->{$_} } grep { $changed{$_} } keys %{ $dropped // {} };
                my @dropped = harness_dropped( \%kept );
                my @changes = map {
                    my $check = $_->{check};
                    map { "- `$check`: $_->{action} `$_->{path}`" } @{ $_->{changes} }
                } @$results;
                my @manual = map {
                    my $check = $_->{check};
                    map { "- `$check`: $_" } @{ $_->{manual} }
                } @$results;

                $spoke->git( q{-C}, "$tree", qw{add -A} );
                my %done = ( repo => $repo, issue_url => $issue->{url}, changes => \@changes, manual => \@manual, ( %kept ? ( dropped => \%kept ) : () ) );
                if ( $spoke->git( q{-C}, "$tree", qw{status --porcelain} ) eq q{} ) {
                    my $todo = join "\n", @manual;
                    $gh->comment( $repo, $issue->{number}, join "\n\n", 'The update of the harness changes no file here.', harness_left(@manual), @manual ? $LEFT_TO_CLAUDE : () );
                    my %next = @manual ? harness_run( $job, $issue_item, spoke_fix => { title => $HARNESS_TITLE }, $todo, 'It changed no file.' ) : ();
                    return $job->finish( { %done, no_change => 1, %next } );
                }
                my %env = prerequisites_env( $job, $config, $tree );
                local @ENV{ keys %env } = values %env;
                my ( $tidy_profile, @tidied ) = tidied( $job, $tree, $results );
                if (@tidied) {
                    $spoke->git( q{-C}, "$tree", qw{add -A} );
                    push @changes, "- perltidy: tidy, with the new `$tidy_profile`, " . files_named(@tidied);
                    $done{tidied} = \@tidied;
                }
                my $what    = join "\n", 'The update of the harness standards, run by the bot.', q{}, @changes;
                my @commit  = ( qw{--quiet -m}, "$HARNESS_TITLE\n\n$what" );
                my @flagged = critic_flagged( $job, $spoke, $tree, $results );
                $done{critic} = \@flagged if @flagged;
                my @todo = ( @manual, @flagged );
                my $todo = join "\n", @todo;
                my $left = harness_left(@todo);

                if ( !eval { App::Clod::Spoke::commit( $tree, @commit ); 1 } ) {
                    my $said  = "git -C $tree commit @commit: ";
                    my $hook  = substr( $@, index( $@, $said ) == 0 ? length $said : 0 ) =~ s{\s+\z}{}r;
                    my $patch = $spoke->git( q{-C}, "$tree", qw{diff --cached --binary} );
                    log_note( $job, 'the hooks of the spoke refused the commit of the update' );
                    $gh->comment( $repo, $issue->{number}, join "\n\n", "The hooks of this repository refused the commit of the update of the harness:\n\n```\n$hook\n```", @dropped, $left, 'A claude run of the bot takes the update on, makes the code pass the hooks, and opens a pull request.' );
                    my %next = harness_run( $job, $issue_item, spoke_fix => { title => $HARNESS_TITLE, patch => "$patch\n" }, @todo ? $todo : 'Nothing more than what the hook refused.', prompt( 'harness-refused', hook => $hook ) );
                    return $job->finish( { %done, refused => $hook, %next } );
                }
                $spoke->push_branch( $tree, $branch );
                my $pull = $gh->create_pull( $repo, { title => $HARNESS_TITLE, head => $branch, base => $base, body => join( "\n\n", $what, @dropped, $left, @todo ? $LEFT_TO_CLAUDE : (), "Closes #$issue->{number}" ) } );
                log_note( $job, "opened $pull->{html_url}" );
                assign_to( $job, $gh, $repo, $pull->{number}, reviewers( $config, $args->{by} ) );
                my %pr   = ( branch => $branch, pr => $pull->{number}, pr_url => $pull->{html_url} );
                my %next = @todo ? harness_run( $job, { %$issue_item, number => $pull->{number}, is_pr => 1, kind => 'address_review' }, spoke_address => { resume => 1 }, $todo, 'It committed what it changed on this branch.' ) : ();
                return $job->finish( { %done, %pr, %next } );
            }
        );
    };
    return App::Clod::Spoke::with_umask( oct '0027', $update );
}

=func harness_dropped

C<(\%dropped)>, what L<App::Clod::Harness/dropped> found for the checks whose
files the update changed.  The paragraph of a pull request or a comment of
L</harness_fix> that shows it as YAML for F<.conformance.yml>, so that a
person decides what of it to keep.  Nothing goes into the instructions of a
claude run: what the repository chose and what is only drift look the same to
the update.

Returns the paragraph as Str, or nothing when C<%dropped> is empty.

    my @dropped = App::Clod::Tasks::harness_dropped( { DistIni => { settings => { license => 'Perl_5' } } } );

=cut

sub harness_dropped ($dropped) {
    return if !%$dropped;
    return join "\n", 'The update replaced files that chose these settings otherwise than the standards, and drops them.  To keep one, add it under `checks` in `.conformance.yml`, and the update keeps it from then on:', q{}, '```yaml', YAML::XS::Dump( { checks => $dropped } ) . '```';
}

=func harness_left

C<(@left)>, the lines of what is left for a person.  The paragraph of a comment
or a pull request of L</harness_fix> that lists them, or says that nothing is
left.

Returns Str, the paragraph.

    my $left = App::Clod::Tasks::harness_left(@manual);

=cut

sub harness_left (@left) {
    return @left ? join( "\n", 'Left for a person:', q{}, @left ) : 'Nothing is left for a person.';
}

=func critic_flagged

C<($job, $spoke, $tree, $results)>, with C<$results> what
L<App::Clod::Harness/update> returned for the checkout C<$tree>.  When the
update changed the critic profile of the spoke, the file of a change of the
check C<CriticProfile>, a line for what is left for a person for each policy
that the code breaks with the new profile and did not break with the one of
C<HEAD>, as L<App::Clod::Harness/new_violations> finds it, with the files
that break it, at most C<$CRITIC_FILES> of them.  Nothing when the update did
not change the profile, or the code breaks nothing new.  It runs perlcritic
with the C<PERL5LIB> and C<PATH> of the caller, which L</harness_fix> sets
from L</prerequisites_env>, as for the hooks.  When perlcritic fails, the job
notes why, and there is nothing.

Returns a list of Str, the lines, or nothing.

    my @flagged = App::Clod::Tasks::critic_flagged( $job, $spoke, $tree, $results );

=cut

my $CRITIC_FILES = 10;

sub critic_flagged ( $job, $spoke, $tree, $results ) {
    my ($profile) = map {
        map { $_->{path} }
          @{ $_->{changes} }
    } grep { $_->{check} eq 'CriticProfile' } @$results;
    return if !defined $profile;
    my $old = eval { $spoke->git( q{-C}, "$tree", 'show', "HEAD:$profile" ) };
    my $new = eval { App::Clod::Harness::new_violations( $tree, $profile, $old ) };
    if ( !$new ) {
        log_note( $job, "could not run perlcritic with the new $profile: " . ( split m{\n}, $@ )[0] );
        return;
    }
    return map { "- `CriticProfile`: with the new `$profile`, perlcritic finds `$_` broken in " . files_named( @{ $new->{$_} } ) } sort keys %$new;
}

=func files_named

C<(@files)>.  The files, each quoted as code and joined by commas, for a line of
a comment or a pull request of L</harness_fix>, and for L</floor_note>.  Past C<$CRITIC_FILES> of
them, it says how many more there are.

Returns Str.

    my $named = App::Clod::Tasks::files_named(@files);

=cut

sub files_named (@files) {
    my @shown = map { "`$_`" } @files[ 0 .. List::Util::min( $#files, $CRITIC_FILES - 1 ) ];
    my $more  = @files > @shown ? ', and ' . ( @files - @shown ) . ' more' : q{};
    return join( ', ', @shown ) . $more;
}

=func tidied

C<($job, $tree, $results)>, with C<$results> what
L<App::Clod::Harness/update> returned for the checkout C<$tree>.  When the
update wrote a F<.perltidyrc>, as a change of any check, the path of that
profile, then the Perl files that L<App::Clod::Harness/tidy> changed with it.
Nothing when the update did not write one.  A new tidy profile leaves every
file that it does not like for the first commit that touches the file, which
then holds a reformat around its change.  So the update tidies them all at
once.  It runs perltidy with the C<PATH> of the caller, which L</harness_fix>
sets from L</prerequisites_env>, as for the hooks.  When perltidy fails, the
job notes why, and there is nothing.

Returns a list of Str: the profile, then the files.  The list is empty when
there is no new profile, or perltidy changed nothing.

    my ( $profile, @tidied ) = App::Clod::Tasks::tidied( $job, $tree, $results );

=cut

sub tidied ( $job, $tree, $results ) {
    my ($profile) = grep { local ($_) = $_; Mojo::File->new($_)->basename eq '.perltidyrc' } map {
        map { $_->{path} }
          @{ $_->{changes} }
    } @$results;
    return if !defined $profile;
    my @tidied = eval { App::Clod::Harness::tidy( $tree, $profile ) };
    if ($@) {
        log_note( $job, "could not run perltidy with the new $profile: " . ( split m{\n}, $@ )[0] );
        return;
    }
    return @tidied ? ( $profile, @tidied ) : ();
}

=func harness_run

C<($job, $item, $task, \%args, $left, $done)>.  Queues the claude run of
L</harness_fix> for what the update left for a person: a C<$task> on
C<$item>, with C<%args> and the instructions of
F<share/prompts/harness.md>, where C<$left> lists what is left and C<$done>
says what the update did.  The job has the notes C<origin> and C<repo>, and
C<harness>, the repository, so the dashboard offers no second fix while it
waits or runs.  Returns C<next> for the result of the job, the task and id of
that run.  The caller queues it last, after every call to GitHub, so that a
retry of a job that failed does not queue a second run.

Returns a list of one key and value pair: C<next>, and a HashRef of C<task>
and C<id>.

    my %next = App::Clod::Tasks::harness_run( $job, $item, spoke_fix => { title => 'Meet the harness standards' }, $left, 'It changed no file.' );

=cut

sub harness_run ( $job, $item, $task, $args, $left, $done ) {
    my $repo = $item->{repo};
    my %args = ( item => $item, repo => $repo, %$args, instructions => prompt( harness => left => $left, done => $done ) );
    my $id   = $job->minion->enqueue( $task => [ \%args ], { notes => { origin => origin_of($item), repo => $repo, harness => $repo } } );
    log_note( $job, "queued $task job $id for what the update left for a person" );
    return ( next => { task => $task, id => $id } );
}

=func self_check

Every half hour.  Removes the L</evidence> of each job that no run added to
for C<$EVIDENCE_SECONDS>, and the directories of jobs that L</sweep_work>
finds, as C<swept>, their ids.  Says whether the bot is up to date: C<running>, the commit
that the worker runs, from the helper C<running> of L<App::Clod>, and
C<checkout>, the L<App::Clod/checkout> after a fetch, with C<head>,
C<upstream>, its upstream branch, and C<behind> and C<ahead>, the commits
between the two.  And C<plugins>, from L<App::Clod::Claude/plugins>, for the
account that claude runs as.  With an C<agent_lib>, C<agent_deps>: the tools
of L</agent_tools> that it lacks, and the programs of
L<App::Clod::Deps/stale_programs>, as C<missing>, and those with a newer
release, as C<outdated>.  With a C<local_lib>, C<deps>, the modules there
that have a newer release, from L<App::Clod::Deps/outdated>.  A part that
fails has its error in place of its result, as C<checkout> with C<error>,
C<plugin_error>, C<deps_error> or C<agent_deps_error>.  With no checkout, there is no C<checkout>.
With C<system_packages>, C<system_packages> from L</host_packages>, and
C<system_host>, the distribution of the host that it resolved for, from
L<App::Clod::Packages/os_release>, or C<system_packages_error>.

Returns Bool, what C<finish> or C<fail> of L<Minion::Job> returns: true when Minion stored the new state of the job.

    my $ok = App::Clod::Tasks::self_check( $job, $config );

=cut

sub self_check ( $job, $config ) {
    prune_history( $job->minion, q{self_check} );
    App::Clod::Evidence->new( root => $config->{evidence} )->prune($EVIDENCE_SECONDS);
    my %result = ( checked_at => time, running => $job->app->running, swept => [ sweep_work( $job, $config ) ] );
    if ( my $dir = App::Clod::checkout() ) {
        my $git = spoke( $config, 'App-Clod' );
        $result{checkout} = eval {
            $git->git_remote( q{-C}, "$dir", qw{fetch --quiet origin} );
            my %at = map { local ($_) = $_; $_ => $git->git( q{-C}, "$dir", 'rev-parse', $_ eq 'head' ? 'HEAD' : '@{upstream}' ) } qw{head upstream};
            my ( $behind, $ahead ) = split m{\s+}, $git->git( q{-C}, "$dir", qw{rev-list --count --left-right}, '@{upstream}...HEAD' );
            +{ %at, behind => 0 + $behind, ahead => 0 + $ahead };
        } // { error => ( split m{\n}, $@ )[0] };
    }
    $result{plugins} = eval { claude($config)->plugins } // do { $result{plugin_error} = ( split m{\n}, $@ )[0]; [] };
    if ( my $lib = $config->{local_lib} ) {
        $result{deps} = eval { App::Clod::Deps::outdated($lib) } // do { $result{deps_error} = ( split m{\n}, $@ )[0]; [] };
    }
    if ( my $lib = $config->{agent_lib} ) {
        $result{agent_deps} = eval {
            my @tools = agent_tools($config);
            +{ missing => [ App::Clod::Deps::missing( $lib, @tools ), App::Clod::Deps::stale_programs($lib) ], outdated => App::Clod::Deps::outdated($lib) };
        } // do { $result{agent_deps_error} = ( split m{\n}, $@ )[0]; { missing => [], outdated => [] } };
    }
    if ( $config->{system_packages} ) {
        $result{system_packages} = eval {
            my %host = App::Clod::Packages::os_release();
            $result{system_host} = \%host;
            my $minion = $job->minion;
            host_packages( $config, last_result( $minion, 'harness_scan' ), %host );
        } // do { $result{system_packages_error} = ( split m{\n}, $@ )[0]; {} };
    }
    return $job->finish( \%result );
}

=func host_packages

C<($config, $scan, %host)>, with C<$scan> the result of the last L</harness_scan>.
What the host lacks of what each spoke declares there, as L</lacks_of> finds
it, for C<%host>, the distribution of the host from
L<App::Clod::Packages/os_release>.  A hash of each spoke that lacks something
to what L</lacks_of> returns for it.  It asks once about a package that two
spokes declare.

The scan reads the declarations, because it fetches each spoke anyway, and
this check finds what the host has, because it is cheap, and runs again after
L</packages_install>, as L</recheck> queues it.  So an install clears its item
without a new scan of every spoke.

Returns HashRef, empty when no spoke lacks anything.

    my $lacks = App::Clod::Tasks::host_packages( $config, $scan, App::Clod::Packages::os_release() );

=cut

sub host_packages ( $config, $scan, %host ) {
    my %has;
    my $declared = ( $scan // {} )->{system_packages} // {};
    my %lacks    = map {
        my $lacks = lacks_of( $config, $declared->{$_}, \%host, \%has );
        $lacks ? ( $_ => $lacks ) : ();
    } sort keys %$declared;
    return \%lacks;
}

=func resolved

C<($config, $declared, \%host)>.  The declaration C<$declared>, as
L<Dist::Conformance::Check::SystemPackages/declared> reads it, resolved for the
C<packager> of C<system_packages> and C<%host>, as
L<Dist::Conformance::Check::SystemPackages/resolve> resolves it.  Dies when
C<resolve> dies.

Returns HashRef, what C<resolve> returns.

    my $resolved = App::Clod::Tasks::resolved( $config, $declared, \%host );

=cut

sub resolved ( $config, $declared, $host ) {
    return Dist::Conformance::Check::SystemPackages->resolve( $declared, packager => $config->{system_packages}{packager}, %$host );
}

=func lacks_of

C<($config, $declared, \%host, \%has)>.  What the host lacks of one
declaration, C<$declared>, as L</resolved> resolves it.  C<%has>
keeps whether the host has each package that it asked about, so a caller that
passes the same hash for several declarations asks once about each package.
Undef when the host lacks nothing, and else a hash of:

=over

=item needs

Each dependency whose package is not installed, a C<{name, package}>, and
C<archive>, the source that the package comes from, when the host does not
have it yet, as L<App::Clod::Packages/has_source> asks.

=item missing

The packages of C<needs>, which an install installs.

=item sources

The archives of C<needs>, once each, which an install adds.

=item unresolved

The names of the dependencies that the spoke declares no package for on this
host.

=item failing

Each a C<{program, dependency, error}>: the test of a dependency that fails,
as L<App::Clod::Packages/program_error> runs it, as the account of
L</claude>.  The tests run only when no package of the spoke is missing,
because a test of a package that is not installed fails anyway.

=back

A declaration that does not resolve for this host has only C<error>, why, and
empty lists.

Returns HashRef or undef, as above.

    my $lacks = App::Clod::Tasks::lacks_of( $config, $declared, \%host, \%has );

=cut

sub lacks_of ( $config, $declared, $host, $has = {} ) {
    my $packager = $config->{system_packages}{packager};
    my $resolved = eval { resolved( $config, $declared, $host ) };
    return { needs => [], missing => [], sources => [], unresolved => [], failing => [], error => $@ =~ s{\s+\z}{}r } if !$resolved;
    my %source = map { $_->{name} => $_ } grep { !App::Clod::Packages::has_source( $packager, $_ ) } @{ $resolved->{sources} };
    my @needs  = map {
        my $archive = defined $_->{source} ? $source{ $_->{source} } : undef;
        +{ name => $_->{name}, package => $_->{package}, archive => $archive };
    } grep { defined $_->{package} && !( $has->{ $_->{package} } //= App::Clod::Packages::installed( $packager, $_->{package} ) ? 1 : 0 ) } @{ $resolved->{needs} };
    my $claude  = claude($config);
    my @failing = @needs ? () : map {
        my $error = App::Clod::Packages::program_error( $claude, $_->{test} );
        defined $error ? { program => $_->{test}, dependency => $_->{name}, error => $error } : ();
    } grep { defined $_->{test} } @{ $resolved->{needs} };
    my @unresolved = @{ $resolved->{unresolved} };
    return if !@needs && !@failing && !@unresolved;
    return {
        needs   => \@needs,
        missing => [ List::Util::uniq( map { $_->{package} } @needs ) ],
        sources => [
            do {
                my %seen;
                grep { defined && !$seen{ $_->{name} }++ } map { $_->{archive} } @needs;
            }
        ],
        unresolved => \@unresolved,
        failing    => \@failing,
    };
}

=func self_update

From the Update button of the dashboard.  Brings every part of the bot that
L</self_check> compares up to date, in this order:

=over

=item 1.

Pulls the L<App::Clod/checkout> from its upstream, fast forward only.  With a
C<local_lib>, when the worker runs another commit than the checkout then has,
it installs there what that commit needs, as L<App::Clod::Deps/install_deps>
does.  When the pull or the install dies, the job fails, and nothing after
it runs or restarts.  A bot that runs from no checkout skips this step.

=item 2.

With a C<local_lib>, upgrades the modules there that have a newer release, as
L<App::Clod::Deps/upgrade> does.

=item 3.

With an C<agent_lib>, installs the tools of L</agent_tools> that it lacks,
and the programs of L<App::Clod::Deps/install_programs>, and upgrades those
there with a newer release.

=item 4.

Updates each plugin that L<App::Clod::Claude/is_behind> finds behind its
marketplace, with C<claude plugin update>, for the account that claude runs
as, in the scope that L<App::Clod::Claude/plugins> gives.  Without a scope,
Claude Code would pick one from the directory of the worker.

=back

A step of 2 to 4 that dies does not stop the next one.  Then it queues a
L</recheck>, and an L</assets_fetch>, which the restarted worker runs, so that
it downloads the files that the new commit names.  Then it restarts the units of C<restart_units>, as
L</restart_and_finish> does, when the worker would otherwise run old code: a
commit that it does not run, or a module of C<local_lib> that it upgraded.
The next claude run loads the tools of the agent and the plugins, so they
restart nothing.

Its result has C<from> and C<to>, the head before and after the pull,
C<upgraded> and C<agent_upgraded>, what it found outdated,
C<agent_installed>, the tools that it installed, C<updated>, the ids of the
plugins, and C<restarted>, the units.  When a step died, the job fails, after
the restart, with C<error>, which names each such step and why.

Returns Bool, what C<finish> or C<fail> of L<Minion::Job> returns.  Returns
nothing when it restarts the units, as L</restart_and_finish> does.  Dies
when the pull or the install of step 1 dies.

    my $ok = App::Clod::Tasks::self_update( $job, $config );

=cut

our $CGROUP = '/proc/self/cgroup';

=func recheck

C<($job)>.  Queues a L</self_check>, so that the action items of the dashboard
show what the button of C<$job> changed, as L</after_restart> does.

    App::Clod::Tasks::recheck($job);

=func after_restart

C<($job, $task)>.  Queues a job of C<$task>, with no arguments, that waits
C<$RECHECK_DELAY> seconds, so that it does not start in the worker that
C<$job> then restarts.  The restarted worker runs it with the code of the new
commit.  No second one, while one waits.

    App::Clod::Tasks::after_restart( $job, 'assets_fetch' );

=cut

our $RECHECK_DELAY = 60;

sub recheck ($job) {
    return after_restart( $job, 'self_check' );
}

sub after_restart ( $job, $task ) {
    my $minion = $job->minion;
    return if App::Clod::Jobs::count( $minion, { tasks => [$task], states => ['inactive'] } );
    $minion->enqueue( $task => [] => { delay => $RECHECK_DELAY } );
    return;
}

=func assets_fetch

C<($job, $config)>.  Downloads the files of the pages, as
L<App::Clod::Assets/install> does.
L</self_update> queues it, so that the worker that runs the new commit
downloads the files that this commit names.  Its result has C<downloaded>,
the paths.

Returns Bool, what C<finish> of L<Minion::Job> returns.  Dies as
L<App::Clod::Assets/fetch> dies, which fails the job.

    my $ok = App::Clod::Tasks::assets_fetch( $job, $config );

=cut

sub assets_fetch ( $job, $config ) {
    my @fetched = App::Clod::Assets::install($config);
    return $job->finish( { downloaded => \@fetched } );
}

sub self_update ( $job, $config ) {
    my ( $lib, $agent ) = @$config{qw{local_lib agent_lib}};
    my %result = ( upgraded => [], updated => [] );
    my $new    = 0;
    if ( my $dir = App::Clod::checkout() ) {
        my $git = spoke( $config, 'App-Clod' );
        $result{from} = $git->git( q{-C}, "$dir", qw{rev-parse HEAD} );
        $git->git_remote( q{-C}, "$dir", qw{fetch --quiet origin} );
        $git->git( q{-C}, "$dir", qw{merge --ff-only --quiet}, '@{upstream}' );
        $result{to} = $git->git( q{-C}, "$dir", qw{rev-parse HEAD} );
        $new = $result{to} ne ( ( $job->app->running // {} )->{sha} // q{} );
        App::Clod::Deps::install_deps( $lib, $dir ) if $new && $lib;
    }

    my @errors;
    my $step = sub ( $name, $code ) {
        push @errors, "$name: " . ( $@ =~ s{\s+\z}{}r ) if !eval { $code->(); 1 };
        return;
    };
    $step->( 'upgrade of local_lib' => sub { $result{upgraded} = App::Clod::Deps::upgrade($lib) } ) if $lib;
    $step->(
        'tools of the agent' => sub {
            my @missing = App::Clod::Deps::missing( $agent, agent_tools($config) );
            App::Clod::Deps::install( $agent, @missing );
            App::Clod::Deps::install_programs($agent);
            @result{qw{agent_installed agent_upgraded}} = ( \@missing, App::Clod::Deps::upgrade($agent) );
        }
    ) if $agent;
    $step->(
        plugins => sub {
            my $claude = claude($config);
            $result{updated} = [ map { local ($_) = $_; $claude->cli( qw{plugin update --scope}, @{$_}{qw{scope id}} ); $_->{id} } grep { App::Clod::Claude::is_behind($_) } @{ $claude->plugins } ];
        }
    );
    recheck($job);
    after_restart( $job, 'assets_fetch' );
    $result{error} = join q{; }, @errors if @errors;
    return restart_and_finish( $job, $config, \%result ) if $new || @{ $result{upgraded} };
    my $end = @errors ? 'fail' : 'finish';
    return $job->$end( { %result, restarted => [] } );
}

=func restart_and_finish

C<($job, $config, \%result)>.  Restarts the units of C<restart_units>, and
finishes the job with C<%result> and C<restarted>, the units, or fails it
with them when C<%result> has an C<error>.  It restarts
its own unit, the one that its process runs in, last, after it finishes,
because the restart stops it.  With no C<restart_units>, it restarts nothing,
and C<restart> in the result says that a person must.

Returns Bool, what C<finish> or C<fail> of L<Minion::Job> returns, when there
is no unit to restart.  Returns nothing when it restarts units.

    return App::Clod::Tasks::restart_and_finish( $job, $config, \%result );

=cut

sub restart_and_finish ( $job, $config, $result ) {
    my $end   = defined $result->{error} ? 'fail' : 'finish';
    my @units = @{ $config->{restart_units} };
    return $job->$end( { %$result, restarted => [], restart => 'restart_units names no unit, so a person must restart the bot' } ) if !@units;
    my $own    = own_unit() // q{};
    my @others = grep { $_ ne $own } @units;
    foreach my $unit (@others) { restart_unit($unit) }
    my @mine = grep { $_ eq $own } @units;
    $job->$end( { %$result, restarted => [ @others, @mine ] } );
    foreach my $unit (@mine) { restart_unit($unit) }
    return;
}

=func agent_tools

C<($config)>.  The modules that the agent lib must hold: the tools of
C<@App::Clod::Deps::TOOLS>, and the policy of each critic profile of the
standards, as L<App::Clod::Harness/critic_profiles> finds them.  So a policy
that the standards add reaches the agent with the next install, and no
provision.

Returns a list of Str, the names of the modules.

    my @tools = App::Clod::Tasks::agent_tools($config);

=cut

sub agent_tools ($config) {
    my @profiles = App::Clod::Harness::critic_profiles( $config->{harness}, cache => $config->{conformance_cache} );
    return ( @App::Clod::Deps::TOOLS, App::Clod::Deps::policies(@profiles) );
}

=func own_unit

The systemd unit that this process runs in, from F</proc/self/cgroup>, such as
C<clod-worker-example.test.service>.  Undef outside a unit.

Returns Str or undef.

    my $unit = App::Clod::Tasks::own_unit() // 'not in a unit';

=cut

sub own_unit {
    open my $fh, '<', $CGROUP or return;
    my ($unit) = map { m{/([^/]+[.]service)$} } <$fh>;
    close $fh or return;
    return $unit;
}

=func restart_unit

C<($unit)>.  Restarts the unit with C<sudo -n /usr/bin/systemctl restart
--no-block>, which is the command that the clod recipe grants, as it is
written.  It returns once systemd has queued the restart.  A restart that
waited could not return for the unit of the worker, because the stop of the
worker waits for its jobs, and this one among them.  Dies with what sudo or
systemctl said if it fails.

    App::Clod::Tasks::restart_unit('clod-worker-test.test.service');

=cut

sub restart_unit ($unit) {
    my $err = q{};
    IPC::Run::run( [ qw{sudo -n /usr/bin/systemctl restart --no-block}, $unit ], '<', \undef, '>', \my $out, '2>', \$err ) or die "restart $unit: $err\n";
    return;
}

=func packages_install

C<($job, $config, $args)>, where C<$args> has C<repo>, C<packages>, the
names that the last L</self_check> found missing for that spoke, and
C<sources>, the archives that it found missing for them, from the dashboard.
Runs the C<installer> of C<system_packages> with sudo, as
L<App::Clod::Packages/install> does.  With sources, it writes them, one JSON
object on each line, to F<sources.jsonl> in the directory of the job under
F<work> of the workspace, passes that file, and removes the directory
afterwards.  It queues a L</recheck>, so that the
item clears, or shows what still fails.  Its result has C<repo>,
C<packages>, C<sources>, the names of the archives, and C<output>, what the installer printed.  When the installer
fails, the job fails with that as C<error>.

With C<resume>, the id of a job whose branch needs these packages, as
L</waits_for_packages> says, an install that works also L</resume>s the work
of that job.  Then the result has C<resumed>, the id of the job that goes on
with it.

Returns Bool, what C<finish> or C<fail> of L<Minion::Job> returns: true when Minion stored the new state of the job.

    my $ok = App::Clod::Tasks::packages_install( $job, $config, { repo => 'Owner/Name', packages => ['ffmpeg'], sources => [] } );

=cut

sub packages_install ( $job, $config, $args ) {
    my $how      = $config->{system_packages} // return $job->fail( { error => 'clod.conf has no system_packages' } );
    my @packages = @{ $args->{packages} // [] };
    return $job->fail( { error => 'there is no package to install' } ) if !@packages;
    my @sources = @{ $args->{sources} // [] };
    my %result  = ( repo => $args->{repo}, packages => \@packages, sources => [ map { $_->{name} } @sources ] );
    my $dir     = Mojo::File->new( $config->{workspace}, 'work', $job->id );
    my $output  = eval {
        my $file = @sources ? $dir->make_path->child('sources.jsonl')->spew( join q{}, map { local ($_) = $_; Mojo::JSON::encode_json($_) . "\n" } @sources ) : undef;
        App::Clod::Packages::install( $how->{installer}, $file ? "$file" : undef, @packages );
    };
    my $error = $@;
    $dir->remove_tree;
    recheck($job);
    return $job->fail( { %result, error => $error } ) if !defined $output;
    my $resumed = defined $args->{resume} ? resume( $job, $args->{resume} ) : undef;
    return $job->finish( { %result, output => $output, ( $resumed ? ( resumed => $resumed ) : () ) } );
}

=func pending_info

C<($minion, $task, $repo, $note)>.  The newest job of C<$task> that waits or
runs, as L<App::Clod::Jobs/list> gives it, or undef.  With C<$repo>, only a job
with that value in its notes counts: in the note C<$note>, which is C<repo>
unless it is given.

Returns HashRef or undef: the job, or undef.

    my $info = App::Clod::Tasks::pending_info( $minion, 'self_check' );

=cut

sub pending_info ( $minion, $task, $repo = undef, $note = 'repo' ) {
    return List::Util::first { !defined $repo || ( $_->{notes}{$note} // q{} ) eq $repo } @{ App::Clod::Jobs::list( $minion, { tasks => [$task], states => [qw{inactive active}] } ) };
}

=func pending_job

C<($minion, $task, $repo, $note)>.  The id of the job that L</pending_info>
finds, or undef.

Returns Int or undef: the id, or undef.

    my $id = App::Clod::Tasks::pending_job( $minion, 'packages_install', 'Owner/Name' );

=cut

sub pending_job ( $minion, $task, $repo = undef, $note = 'repo' ) {
    my $info = pending_info( $minion, $task, $repo, $note ) or return;
    return $info->{id};
}

=func queue_install

C<($minion, $repo, $lacks)>, with C<$lacks> what L</lacks_of> returns for the
spoke C<$repo>.  Queues a L</packages_install> of its C<missing> packages and
its C<sources>, noted with C<repo>, and returns the id.  If one waits or runs
for C<$repo> already, it returns the id of that one, and queues none.

Returns Int, the id of the job.

    my $id = App::Clod::Tasks::queue_install( $minion, 'Owner/Name', $lacks );

=cut

sub queue_install ( $minion, $repo, $lacks ) {
    return pending_job( $minion, 'packages_install', $repo ) // $minion->enqueue( packages_install => [ { repo => $repo, packages => $lacks->{missing}, sources => $lacks->{sources} // [] } ], { notes => { repo => $repo } } );
}

=func packages_restore

Queued by the provisioner when the worker starts on a host that it built
again.  Queues a L</packages_install> with L</queue_install> for each spoke
that lacks a package that it declares, as L</host_packages> finds it from the
last L</harness_scan>.  So a new host gets the packages that the dashboard
installed on the host before it, with no click.  It installs only what each
spoke declares on its default branch, as the button does.  Its result has
C<queued>, a hash of each spoke to the id of its install.  Without
C<system_packages>, it queues nothing.  When the host cannot be read, the job
fails, and the dashboard still has the buttons.

Returns Bool, what C<finish> or C<fail> of L<Minion::Job> returns: true when Minion stored the new state of the job.

    my $ok = App::Clod::Tasks::packages_restore( $job, $config );

=cut

sub packages_restore ( $job, $config ) {
    return $job->finish( { queued => {} } ) if !$config->{system_packages};
    my $minion = $job->minion;
    my $lacks  = host_packages( $config, last_result( $minion, 'harness_scan' ), App::Clod::Packages::os_release() );
    my %queued = map { $_ => queue_install( $minion, $_, $lacks->{$_} ) } grep { @{ $lacks->{$_}{missing} // [] } } sort keys %$lacks;
    return $job->finish( { queued => \%queued } );
}

=func resume

C<($job, $from)>.  Queues a L</spoke_address> with C<resume> on the pull
request of the job C<$from>, whose branch needed system packages that the
host has now.  Its instructions, F<share/prompts/resume.md>, say that the
packages are installed, and that the run must finish the work and run the
tests.  It notes C<resumed>, the id of the new job, on the job C<$from>.
Returns that id.

A Minion lock named after C<$from> lets the work of one job resume once, so a
second install for it resumes nothing, and returns undef.  So does a job
C<$from> that is gone, or whose result needs no packages.

Returns Int, the id of the new job, or nothing.

    my $resumed = App::Clod::Tasks::resume( $job, $args->{resume} );

=cut

sub resume ( $job, $from ) {
    my $minion = $job->minion;
    my $source = $minion->job($from);
    my $info   = $source                       ? $source->info   : {};
    my $result = ref $info->{result} eq 'HASH' ? $info->{result} : {};
    return log_note( $job, "job $from waits for no system package, so nothing resumes" ) if !$result->{needs_packages};
    return log_note( $job, "the work of job $from has resumed already" )                 if !$minion->lock( "resume:$from", $CLAIM_SECONDS );

    my $item = { %{ $info->{args}[0]{item} }, number => $result->{pr}, is_pr => 1, kind => 'address_review' };
    my $args = { item => $item, repo => $result->{repo}, resume => 1, instructions => prompt( resume => packages => join q{, }, @{ $result->{packages} } ) };
    my $id   = $minion->enqueue( spoke_address => [$args], { notes => { origin => origin_of($item), repo => $result->{repo}, resumes => 0 + $from } } );
    $source->note( resumed => $id );
    log_note( $job, "queued spoke_address job $id to finish " . origin_of($item) );
    return $id;
}

=func refresh_references

After each L</spoke_sweep>.  Refreshes the reference worktree of every spoke,
one after another, which L</prepare_hub> reads.  A spoke that fails does not
stop the rest.  Its result has C<refreshed>, the count, and C<errors>, a hash of
repository to error.

Returns Bool, what C<finish> or C<fail> of L<Minion::Job> returns: true when Minion stored the new state of the job.

    my $ok = App::Clod::Tasks::refresh_references( $job, $config );

=cut

sub refresh_references ( $job, $config ) {
    prune_history( $job->minion, q{refresh_references} );
    my $gh = github($config);
    my ( $refreshed, %errors ) = (0);
    for my $repo ( @{ spokes( $job->minion, $config ) } ) {
        if ( eval { spoke( $config, $repo )->refresh_reference( default_branch( $gh, $repo ) ); 1 } ) {
            $refreshed++;
        }
        else { $errors{$repo} = ( split m{\n}, $@ )[0] }
    }
    return $job->finish( { checked_at => time, refreshed => $refreshed, errors => \%errors } );
}

# The items of the search $query over the repositories of $owner that are in
# %$spoke, each with repo, its Owner/Name.
my sub spoke_items ( $gh, $spoke, $owner, $query ) {
    return [ grep { $spoke->{ $_->{repo} } } map { +{ %$_, repo => ( $_->{repository_url} // q{} ) =~ s{\A.*/repos/}{}r } } @{ $gh->search_issues("user:$owner $query") } ];
}

=func assigned_sweep

Every fifteen minutes.  Lists the open issues and pull requests assigned to the
bot in every spoke, for the Work tab, which shows those that have no job.  It
makes one search for each owner of a spoke and keeps the items of the spokes,
as L</activity_sweep> does.  Its result has C<checked_at>, C<issues>, and
C<errors>, a hash of owner to error.  The issues of an owner that fails are
not listed.

Returns Bool, what C<finish> or C<fail> of L<Minion::Job> returns: true when Minion stored the new state of the job.

    my $ok = App::Clod::Tasks::assigned_sweep( $job, $config );

=cut

sub assigned_sweep ( $job, $config ) {
    prune_history( $job->minion, q{assigned_sweep} );
    my $gh    = github($config);
    my %spoke = map { $_ => 1 } @{ spokes( $job->minion, $config ) };
    my ( @issues, %errors );
    for my $owner ( List::Util::uniq( map { ( split m{/} )[0] } sort keys %spoke ) ) {
        my $list = eval { spoke_items( $gh, \%spoke, $owner, "is:open assignee:$config->{bot}" ) };
        if ( !$list ) { $errors{$owner} = $@; next }
        push @issues, map { { repo => $_->{repo}, number => $_->{number}, title => $_->{title}, url => $_->{html_url}, is_pr => $_->{pull_request} ? 1 : 0, updated_at => $_->{updated_at} } } @$list;
    }
    return $job->finish( { checked_at => time, issues => \@issues, errors => \%errors } );
}

=func activity_sweep

Every fifteen minutes.  Counts, over the hub and every spoke, the open issues
that nobody is assigned to, the issues opened in the last seven days, and the
pull requests merged in the last seven days.  Pull requests are not issues.
It makes one search for each count and each owner of a spoke, and keeps the
items of the spokes, because GitHub allows 30 searches a minute, and a search
for each spoke went over that.  For an owner of C<spoke_orgs>, whose spokes are
its public repositories that are not archived, the search says so with
C<is:public archived:false>, and the sweep reads only the C<total_count>, one
request for each count.  The search cannot leave out a fork, as the spokes
do, so the issues and pull requests of a fork in such an organization count.  For
another owner, the spokes can be a part of its repositories, so the sweep reads
every item and keeps those of the spokes.  Its result has C<checked_at>, C<unassigned>,
C<opened_7d>, C<merged_7d>, and C<errors>, a hash of owner to error.  An owner
that fails adds nothing to any of the three counts.

Returns Bool, what C<finish> or C<fail> of L<Minion::Job> returns: true when Minion stored the new state of the job.

    my $ok = App::Clod::Tasks::activity_sweep( $job, $config );

=cut

sub activity_sweep ( $job, $config ) {
    prune_history( $job->minion, q{activity_sweep} );
    my $gh    = github($config);
    my $since = POSIX::strftime( '%Y-%m-%dT%H:%M:%SZ', gmtime( time - 7 * $DAY ) );
    my %query = ( unassigned => 'is:issue is:open no:assignee', opened_7d => "is:issue created:>=$since", merged_7d => "is:pr is:merged merged:>=$since" );
    my %spoke = map { $_     => 1 } @{ spokes( $job->minion, $config ) };
    my %org   = map { fc($_) => 1 } @{ $config->{spoke_orgs} // [] };
    my ( %total, %errors );
    for my $owner ( List::Util::uniq( map { ( split m{/} )[0] } sort keys %spoke ) ) {
        my %count;
        my $ok = eval {
            for my $what ( sort keys %query ) {
                $count{$what} =
                    $org{ fc $owner }
                  ? $gh->search_count("user:$owner is:public archived:false $query{$what}")
                  : scalar @{ spoke_items( $gh, \%spoke, $owner, $query{$what} ) };
            }
            1;
        };
        if ( !$ok ) {
            $errors{$owner} = $@;
            next;
        }
        $total{$_} += $count{$_} for keys %count;
    }
    return $job->finish( { checked_at => time, unassigned => $total{unassigned} // 0, opened_7d => $total{opened_7d} // 0, merged_7d => $total{merged_7d} // 0, errors => \%errors } );
}

=func spoke_sweep

Every fifteen minutes, also when C<spoke_orgs> is empty.  When it is done, it
queues L</refresh_references>, unless one waits or runs already.  Before it
asks, it runs the repair of Minion, which fails each job whose worker sent no
heartbeat for C<missing_after>.  A refresh that died with its worker, for
example on a guest that was destroyed and built again, then holds back new
refreshes for C<missing_after> and one sweep, 45 minutes by default.  Without this repair,
the refresh stays active until a worker runs the repair, which it does every few
hours.  Lists the public
repositories of each organization of C<spoke_orgs>, without forks and archived
ones.  Its result has C<started_at>, the time before the first listing, so
that L</made_repos> can tell whether it saw a repository made since.  If
listing an organization fails, its repositories from the sweep before stay
spokes, so one failed request does not drop them.

It also asks GitHub for the visibility of each repository in C<spokes>.  The
C<dropped> hash of the result maps each one that is not public to the reason,
and L</spokes> leaves those out, so that what a private repository holds does
not reach a public pull request.  If the lookup of a repository fails, the
verdict of the sweep before stands.  That includes a 404, which GitHub also
answers for a private repository that the token cannot see: such a repository
stays a spoke, because treating every failed lookup as private would drop each
spoke during an outage.

    App::Clod::Tasks::spoke_sweep( $job, $config );

=cut

sub spoke_sweep ( $job, $config ) {
    my $minion  = $job->minion;
    my $started = time;
    my $before  = last_result( $minion, 'spoke_sweep' ) // {};
    prune_history( $minion, q{spoke_sweep} );
    my $gh = github($config);
    my %dropped;
    for my $repo ( @{ $config->{spokes} } ) {
        my $info = eval { $gh->repo($repo) };
        if ( !$info ) {
            $dropped{$repo} = $before->{dropped}{$repo} if $before->{dropped}{$repo};
            next;
        }
        my $visibility = $info->{visibility} // ( $info->{private} ? 'private' : 'public' );
        $dropped{$repo} = "its visibility is $visibility, and a spoke must be public" if $visibility ne 'public';
    }
    my ( %by_org, %errors );
    for my $org ( @{ $config->{spoke_orgs} } ) {
        my $list = eval { $gh->org_repos($org) };
        if ( !$list ) {
            $errors{$org} = $@;
            $by_org{$org} = ( $before->{by_org} // {} )->{$org} // [];
            next;
        }
        $by_org{$org} = [ sort map { $_->{full_name} } grep { !$_->{fork} && !$_->{archived} } @$list ];
    }
    $job->finish( { started_at => $started, checked_at => time, by_org => \%by_org, dropped => \%dropped, repos => [ sort map { @$_ } values %by_org ], errors => \%errors } );
    $minion->repair;
    $minion->enqueue('refresh_references') if !$minion->jobs( { tasks => ['refresh_references'], states => [qw{inactive active}] } )->total;
    return;
}

=func upstream_sweep

Every fifteen minutes.  Lists the open pull requests that each of the
C<authorized_users> wrote in a repository that is not ours, so that the
Upstream tab shows which of them need a rebase.  A repository is ours when its
owner is in C<owners> or in C<spoke_orgs>, or owns a spoke, compared without
case.  It makes one search for each user, with
L<App::Clod::GitHub/open_pulls_by>.

Its result has C<checked_at>, C<pulls> and C<errors>, a hash of login to
error.  Each pull request has C<url>, C<repo>, C<number>, C<title>,
C<author>, C<login>, the user whose search found it, C<draft>, C<updated_at>,
C<mergeable>, C<review> and C<ci>, the state of the checks of its last
commit.  The ones whose C<mergeable> is C<CONFLICTING> come first, then the
newest.

GitHub answers C<UNKNOWN> for C<mergeable> until it has computed it, and it
starts when somebody asks.  So for C<UNKNOWN> the sweep keeps what the sweep
before recorded for the same URL, if it recorded anything.  If the search of a
user fails, the pull requests that the sweep before found for that user stay,
so that one failed request does not hide a conflict.

Returns Bool, what C<finish> or C<fail> of L<Minion::Job> returns: true when Minion stored the new state of the job.

    my $ok = App::Clod::Tasks::upstream_sweep( $job, $config );

=cut

sub upstream_sweep ( $job, $config ) {
    my $minion = $job->minion;
    my $before = last_result( $minion, 'upstream_sweep' ) // {};
    prune_history( $minion, q{upstream_sweep} );
    my %known = map { $_->{url} => $_->{mergeable} } @{ $before->{pulls} // [] };
    my %ours  = map { fc($_)    => 1 } @{ $config->{owners} }, @{ $config->{spoke_orgs} // [] }, map { ( split m{/} )[0] } @{ spokes( $minion, $config ) };
    my $gh    = github($config);
    my ( @pulls, %errors );
    for my $login ( List::Util::uniq( @{ $config->{authorized_users} } ) ) {
        my $found = eval { $gh->open_pulls_by($login) };
        if ( !$found ) {
            $errors{$login} = $@;
            push @pulls, grep { $_->{login} eq $login } @{ $before->{pulls} // [] };
            next;
        }
        for my $pr (@$found) {
            my $repo = $pr->{repository} // {};
            next if $ours{ fc( ( $repo->{owner} // {} )->{login} // q{} ) };
            my $mergeable = $pr->{mergeable} // 'UNKNOWN';
            $mergeable = $known{ $pr->{url} } // $mergeable if $mergeable eq 'UNKNOWN';
            my ($last) = @{ ( $pr->{commits} // {} )->{nodes} // [] };
            push @pulls,
              {
                url        => $pr->{url},
                repo       => $repo->{nameWithOwner},
                number     => $pr->{number},
                title      => $pr->{title},
                author     => ( $pr->{author} // {} )->{login} // $login,
                login      => $login,
                draft      => $pr->{isDraft} ? 1 : 0,
                updated_at => $pr->{updatedAt},
                mergeable  => $mergeable,
                review     => $pr->{reviewDecision},
                ci         => ( ( ( $last // {} )->{commit} // {} )->{statusCheckRollup} // {} )->{state},
              };
        }
    }
    @pulls = sort { ( $a->{mergeable} ne q{CONFLICTING} ) <=> ( $b->{mergeable} ne q{CONFLICTING} ) || -( ( $a->{updated_at} // q{} ) cmp ( $b->{updated_at} // q{} ) ) } @pulls;
    return $job->finish( { checked_at => time, pulls => \@pulls, errors => \%errors } );
}

=func release_sweep

Every hour.  Finds the Perl distributions among the spokes whose work is not
all on CPAN, so that the Releases tab shows which of them are due for a
release.  It asks L</release_state> about each spoke.

Its result has C<checked_at>, C<checked>, the count of the spokes with a
F<dist.ini>, C<dists>, the result of L</release_state> for each of them that
is not C<released>, and C<errors>, a hash of repository to error.  If the
check of a spoke fails, what the sweep before found for that spoke stays, so
that one failed request does not hide a distribution that is due.

Returns Bool, what C<finish> or C<fail> of L<Minion::Job> returns: true when Minion stored the new state of the job.

    my $ok = App::Clod::Tasks::release_sweep( $job, $config );

=cut

sub release_sweep ( $job, $config ) {
    my $minion = $job->minion;
    my $before = last_result( $minion, 'release_sweep' ) // {};
    prune_history( $minion, q{release_sweep} );
    my $gh   = github($config);
    my $cpan = App::Clod::MetaCPAN->new( timeout => $config->{http_timeout} );
    my ( @dists, %errors );
    my $checked = 0;
    for my $repo ( @{ spokes( $minion, $config ) } ) {
        my $dist;
        if ( !eval { $dist = release_state( $gh, $cpan, $repo ); 1 } ) {
            $errors{$repo} = $@;
            push @dists, grep { $_->{repo} eq $repo } @{ $before->{dists} // [] };
            next;
        }
        next if !$dist;
        $checked++;
        push @dists, $dist if $dist->{state} ne 'released';
    }
    return $job->finish( { checked_at => time, checked => $checked, dists => \@dists, errors => \%errors } );
}

=func release_state

C<($gh, $cpan, $repo)>, an L<App::Clod::GitHub> and an L<App::Clod::MetaCPAN>.
Undef when the default branch of C<$repo> has no F<dist.ini>.  Else a hash of
C<repo>, C<name> and C<version>, both from the F<dist.ini>, and C<state>,
one of:

=over

=item C<no_version>

The F<dist.ini> sets no C<version>, as when a plugin gives it, so there is
no version to look for.  Then the hash has no C<version>.

=item C<never_released>

MetaCPAN has no release of the distribution.

=item C<not_uploaded>

MetaCPAN has releases of the distribution, but not this version: the version
was raised and not uploaded.  C<latest> is the newest version on MetaCPAN.

=item C<no_tag>

This version is on MetaCPAN, but the repository has no tag C<$version> or
C<v$version>, so the sweep cannot tell which commit it released.
C<[Git::Tag]> writes one or the other, by its C<tag_format>.

=item C<unreleased_commits>

The default branch has commits after the tag of this version.  C<tag> is the
tag, C<ahead_by> the count of those commits, and C<commits> the first 250 of
them, oldest first, each a hash of C<sha>, C<subject>, the first line of its
message, and C<url>.

=item C<released>

The default branch has nothing after the tag of this version.

=back

It dies when a request to GitHub or MetaCPAN fails, or when the F<dist.ini>
does not parse or names no distribution.

Returns HashRef or undef, as above.

    my $dist = App::Clod::Tasks::release_state( $gh, $cpan, 'Owner/Name' );

=cut

sub release_state ( $gh, $cpan, $repo ) {
    my $ini  = $gh->file( $repo, 'dist.ini' )              // return;
    my $root = Config::INI::Reader->read_string($ini)->{_} // {};
    my %dist = ( repo => $repo, name => $root->{name} // die "The dist.ini of $repo names no distribution\n" );
    return { %dist, state => 'no_version' } if !defined $root->{version};
    my $version  = $dist{version} = $root->{version};
    my @versions = @{ $cpan->versions( $dist{name} ) };
    return { %dist, state => 'never_released' } if !@versions;
    return { %dist, state => 'not_uploaded', latest => $versions[0] } if !List::Util::any { $_ eq $version } @versions;
    my $branch = default_branch( $gh, $repo );

    for my $tag ( $version, "v$version" ) {
        my $compare = $gh->compare( $repo, "refs/tags/$tag", $branch ) // next;
        return { %dist, state => 'released' } if !$compare->{ahead_by};
        my @commits = map { { sha => $_->{sha}, subject => ( split m{\n}, $_->{commit}{message} // q{} )[0], url => $_->{html_url} } } @{ $compare->{commits} // [] };
        return { %dist, state => 'unreleased_commits', tag => $tag, ahead_by => $compare->{ahead_by}, commits => \@commits };
    }
    return { %dist, state => 'no_tag' };
}

=func loc_sweep

Every hour.  Counts the lines of each spoke with L</loc_count>, so that the
Code tab shows how big each spoke is, in which languages, what COCOMO
estimates it would cost to write, and how that changed over time.

Its result has C<checked_at>; C<repos>, a hash of repository to the result
of L</loc_count>; C<errors>, a hash of repository to error; C<unreferenced>,
the spokes that have no reference worktree yet, which it could not count, in
the order of L</spokes>; and C<history>,
a hash of repository to one point for each day, oldest first.  A point has
C<day>, as C<YYYY-MM-DD> in UTC, C<sloc>, C<lloc>, C<files>, and
C<sloc_cost> and C<lloc_cost>, the costs of the COCOMO I and COCOMO II
estimates.  The last sweep of a day replaces the point of that day.

Minion keeps only the last few results of the sweep, so each sweep carries
the history of the sweep before forward, and drops the points older than
C<history_days> of the C<loccount> section of the configuration.  A
repository that is no longer a spoke loses its history.  If the count of a
spoke fails, or it has no reference worktree yet, the count and the history
that the sweep before had for it stay.

Returns Bool, what C<finish> or C<fail> of L<Minion::Job> returns: true when Minion stored the new state of the job.

    my $ok = App::Clod::Tasks::loc_sweep( $job, $config );

=cut

sub loc_sweep ( $job, $config ) {
    my $minion = $job->minion;
    my $before = last_result( $minion, 'loc_sweep' ) // {};
    prune_history( $minion, q{loc_sweep} );
    my $counter = App::Clod::Loccount->new( bin => $config->{loccount}{bin}, timeout => $config->{loccount}{timeout} );
    my $today   = POSIX::strftime( '%Y-%m-%d', gmtime );
    my $oldest  = POSIX::strftime( '%Y-%m-%d', gmtime( time - $config->{loccount}{history_days} * $DAY ) );
    my ( %repos, %errors, %history, @unreferenced );
    for my $repo ( @{ spokes( $minion, $config ) } ) {
        my @kept = grep { $_->{day} gt $oldest } @{ $before->{history}{$repo} // [] };
        my $count;
        if ( !eval { $count = loc_count( $config, $counter, $repo ); 1 } ) {
            $errors{$repo} = $@;
        }
        elsif ( !$count ) { push @unreferenced, $repo }
        if    ( !$count ) {
            $repos{$repo}   = $before->{repos}{$repo} if $before->{repos}{$repo};
            $history{$repo} = \@kept                  if @kept;
            next;
        }
        $repos{$repo} = $count;
        my %point = ( day => $today, sloc_cost => $count->{cocomo}{sloc}{cost}, lloc_cost => $count->{cocomo}{lloc}{cost}, map { $_ => $count->{$_} } qw{sloc lloc files} );
        $history{$repo} = [ ( grep { $_->{day} ne $today } @kept ), \%point ];
    }
    return $job->finish( { checked_at => time, repos => \%repos, errors => \%errors, unreferenced => \@unreferenced, history => \%history } );
}

=func loc_count

C<($config, $counter, $repo)>, where C<$counter> is an L<App::Clod::Loccount>.
Undef when the spoke has no reference worktree yet.  Else what
L<App::Clod::Loccount/count> says about the reference worktree, which
L</refresh_references> keeps at the default branch, and C<commit>, the commit
that it counted, with C<url>, its tree on C<github_web>.  It holds
L<App::Clod::Spoke/locked> while it counts, so that a refresh does not move
the worktree in the middle of the count.  It dies when loccount fails.

Returns HashRef or undef, as above.

    my $count = App::Clod::Tasks::loc_count( $config, $counter, 'Owner/Name' );

=cut

sub loc_count ( $config, $counter, $repo ) {
    my $spoke = spoke( $config, $repo );
    return $spoke->locked(
        sub {
            my $ref = $spoke->reference;
            return if !-d $ref;
            my $commit = $spoke->git( q{-C}, "$ref", qw{rev-parse HEAD} );
            return { %{ $counter->count("$ref") }, commit => $commit, url => "$config->{github_web}/$repo/tree/$commit" };
        }
    );
}

1;

=head1 SYNOPSIS

    use 5.040;
    use App::Clod::Tasks;

    # In the startup of the Mojolicious app, with the validated configuration.
    sub add_tasks ( $app, $config ) {
        App::Clod::Tasks::register( $app, $config );
        App::Clod::Tasks::schedule( $app->minion );
        return;
    }

=head1 DESCRIPTION

Every task takes the configuration first, then the job's arguments.  Each
task is documented at its sub.

An item is the hash that L</inbox_thread> makes from one notification.  Every
job of the change carries it unchanged: C<triage> and C<reply> get it as their
argument, and the jobs that triage plans get it as C<item>, beside C<repo> and
C<instructions> for a spoke job.  Its keys:

=over

=item repo

The C<Owner/Name> of the issue or pull request that the notification is about:
the origin.  A spoke job works in its own C<repo>, which can be another one.

=item number

The number of the issue or pull request in C<repo>.

=item kind

C<fix>, C<review>, C<address_review> or C<reply>, from the reason of the
notification.  A C<reply> that finds a request for a change hands triage a copy
with C<fix>, or C<address_review> on a pull request.

=item is_pr

1 when the origin is a pull request, else 0.

=item title

The title of the origin, for the name of the branch.

=item requester

The authorized user who caused the notification.

=item thread

The id of the notification.  No task reads it.  It is there so that a job in
F</minion> can be traced back to its notification.

=item comment_url

The API URL of the latest comment when the notification came.  No task reads
it either, for the same reason.

=back

The spoke tasks, C<spoke_fix>, C<spoke_review> and C<spoke_address>, work in
L</in_worktree>, which also checks out the C<tool_spokes> for the run, and
their runs get C<spoke_prompt> through L</system_text>.

=cut
