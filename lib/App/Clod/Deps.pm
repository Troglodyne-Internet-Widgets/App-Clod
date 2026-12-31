package App::Clod::Deps;

# ABSTRACT: The Perl modules of the bot, in a local lib that it can upgrade

use 5.040;
no autovivification;
use warnings FATAL => 'all';
use re '/aasx';

use Config              ();
use App::Clod::Spoke    ();
use Config::Tiny        ();
use IPC::Run            ();
use List::Util          ();
use Mojo::File          ();
use Module::Metadata    ();
use Mutex::Flock        ();
use Perl::Critic::Utils ();
use YAML::XS            ();
use version             ();

# The programs, found on the PATH.  A test points them at fakes.
our @DZIL     = ('dzil');
our @CPM      = ('cpm');
our @OUTDATED = ('cpan-outdated');
our @PERLBREW = ('perlbrew');

# The seconds that a build of a perl, or an install of the modules of a spoke
# into it, may take.
our $PERL_TIMEOUT = 7200;

# The cpm resolvers of the later tries of install, in order, which
# share/agent-bin/clod-cpm repeats.  Each takes the version from cpanmetadb and
# the tarball from its mirror: the master of CPAN, then BackPAN.
our @RETRIES = map { "metadb,https://cpanmetadb.plackperl.org/v1.0/,$_" } qw{https://www.cpan.org/ https://backpan.perl.org/};

# The tools of the agent that every spoke needs, beside the policies of the
# critic profiles of the standards.  App::Clod::Config lets a run use them.
our @TOOLS = qw{Perl::Critic Perl::Tidy Devel::NYTProf Dist::Zilla::App::Command::podchecker Dist::Conformance};

# The environment of this process, with the modules of the local libs @libs on
# PERL5LIB in place of those of the worker, so that dzil loads what a reader of
# only those libs can load.
my sub with_libs (@libs) {
    return { %ENV, PERL5LIB => join q{:}, map { "$_/lib/perl5" } @libs };
}

# The environment of perlbrew, and of a perl in the perlbrew root $root, with
# none of the variables of local::lib.  With them, cpanm would install into the
# lib of the worker, and the perl would load what the worker installed.
my sub perlbrew_env ($root) {
    my %env = ( %ENV, PERLBREW_ROOT => "$root" );
    delete @env{qw{PERL5LIB PERL_LOCAL_LIB_ROOT PERL_MM_OPT PERL_MB_OPT}};
    return \%env;
}

# Runs $code with umask 0027, so the group may read what it makes and not
# change it, and puts the umask back, also when $code dies.
my sub group_reads ($code) {
    return App::Clod::Spoke::with_umask( oct '0027', $code );
}

# Runs $code as group_reads does, holding the lock .lock in the perlbrew root
# $root, which it makes, because every worker shares the root.
my sub in_root ( $root, $code ) {
    my $dir  = Mojo::File->new("$root")->make_path;
    my $lock = Mutex::Flock->new( path => $dir->child('.lock')->to_string );
    return group_reads( sub { $lock->synchronize($code) } );
}

# The second number of the version $v, such as 40 for 5.040 and v5.40.2.
my sub series ($v) { return ( split m{[.]}, version->parse($v)->normal )[1] }

# The name of a perl of the series of the floor $floor in a perlbrew root, as
# perlbrew writes it, such as perl-5.40.5, captured.
my sub perl_re ($floor) {
    my $series = series($floor);
    return qr{\b (perl-5[.]$series[.]\d+) \b};
}

# The directories of the modules of each local lib of @libs, for this
# architecture and for every architecture.
my sub lib_dirs (@libs) {
    return map { ( "$_/lib/perl5/$Config::Config{archname}", "$_/lib/perl5" ) } @libs;
}

=func listdeps

C<($checkout, @libs)>.  The modules that the distribution in C<$checkout>
needs, as C<dzil listdeps> names them, without C<perl>.  Each of C<@libs> is
a local lib, and they are optional.  With them, C<dzil> runs with only their
modules on C<PERL5LIB>, and not those of the worker.  So it finds the plugins
that were installed there.

Returns a list of Str, the names of the modules.  Dies as L</run> does when
C<dzil listdeps> fails, which it does when a plugin of F<dist.ini> is not
installed.

    my @modules = App::Clod::Deps::listdeps($checkout);
    my @modules = App::Clod::Deps::listdeps( $checkout, $agent_lib, $lib );

=cut

sub listdeps ( $checkout, @libs ) {
    return grep { $_ ne q{} && $_ ne 'perl' } split m{\n}, run( { dir => "$checkout", ( @libs ? ( env => with_libs(@libs) ) : () ) }, @DZIL, 'listdeps' );
}

=func authordeps

C<($checkout, @libs)>.  What C<dzil> needs to build the distribution in C<$checkout>:
the plugins of its F<dist.ini>, and the modules of its C<; authordep> lines,
as C<dzil authordeps> names them.  Each comes with its version in the syntax of
cpm, such as C<Foo~1.2>, when F<dist.ini> asks for one.  C<dzil authordeps>
reads F<dist.ini> and loads no plugin, so it works when the plugins are
missing, and L</listdeps> does not.

Each of C<@libs> is a local lib, and they are optional.  With them, the list
has only what C<dzil> cannot load at the version that F<dist.ini> asks for,
when it runs with only their modules on C<PERL5LIB>, and not those of the
worker, as C<dzil authordeps --missing> finds it.

Returns a list of Str, the modules.  Dies as L</run> does when C<dzil
authordeps> fails.

    my @modules = App::Clod::Deps::authordeps($checkout);
    my @missing = App::Clod::Deps::authordeps( $checkout, $agent_lib, $lib );

=cut

sub authordeps ( $checkout, @libs ) {
    my @with = @libs ? ( env => with_libs(@libs) ) : ();
    my @only = @libs ? ('--missing')               : ();
    return map { my ( $module, $version ) = split m{ \h* = \h* }x; $version ? "$module~$version" : $module } grep { $_ ne q{} } split m{\n}, run( { dir => "$checkout", @with }, @DZIL, qw{authordeps --versions}, @only );
}

=func install_deps

C<($lib, $checkout)>.  Installs into the local lib C<$lib> what the
distribution in C<$checkout> needs to build, as L</authordeps> names it, and
then what it needs to run, as L</listdeps> names it.  The first install comes
first because C<dzil listdeps> loads every plugin of F<dist.ini>, so a new
plugin that is not installed stops it.

Returns nothing.  Dies as L</install> and L</run> do.

    App::Clod::Deps::install_deps( $lib, $checkout );

=cut

sub install_deps ( $lib, $checkout ) {
    install( $lib, authordeps($checkout) );
    install( $lib, listdeps($checkout) );
    return;
}

=func install

C<($lib, @modules)>.  Installs each module of C<@modules> into the local lib
C<$lib>, with cpm and no tests, whether or not the perl has it already.  It
installs with C<umask 0027>, so the group of the lib may read what it installs
and not change it.  A
module can carry a version range in the syntax of cpm, such as C<Foo~1.2>.

When cpm cannot fetch a distribution, it runs cpm again with the tarballs from
www.cpan.org, and then once more with the tarballs from BackPAN.  The index can
name a release for hours before a mirror has it, and the mirrors do not catch
up in one order: cpm's own mirror, cpan.metacpan.org, can lack a release that
www.cpan.org has, and BackPAN can have one that neither has.  Each try installs
what it can, so a later try needs only what the earlier ones could not fetch.

Returns nothing.  It does nothing when C<@modules> is empty.  Dies with the
error of L</run> when cpm fails to build a distribution, or when the last try
fails too.  It puts the umask back first.

    App::Clod::Deps::install( $lib, 'Mojolicious', 'Minion~10.0' );

=cut

sub install ( $lib, @modules ) {
    return if !@modules;
    my @cpm = ( @CPM, qw{install --without-test -L}, "$lib" );
    group_reads(
        sub {
            my $ok = eval { run( {}, @cpm, @modules ); 1 };
            for my $resolver (@RETRIES) {
                last if $ok || $@ !~ m{\bFAIL\ fetch\ };
                $ok = eval { run( {}, @cpm, '--resolver', $resolver, @modules ); 1 };
            }
            die $@ if !$ok;
        }
    );
    return;
}

=func install_needed

C<($lib, $checkout, @seen)>.  Installs into the local lib C<$lib> what the
distribution in C<$checkout> needs, for an account that has each local lib of
C<@seen> and then C<$lib> on its C<PERL5LIB>, and no other.  First it installs
what C<dzil> needs to build it, as L</authordeps> finds it missing with
C<@seen> and C<$lib>.  Then it installs each module that L</listdeps> names
with them, and that neither they nor the perl itself has.  The
first install comes first because C<dzil listdeps> loads every plugin of
F<dist.ini>, so a plugin that is not installed stops it.

The C<PERL5LIB> of this process does not count, because the agent cannot read
the local lib of the worker.  So C<$lib> gets a module that only the worker
has.  C<dzil> runs with C<@seen> and C<$lib> too, so one of them, or the perl,
must have Dist::Zilla.

A checkout with no F<dist.ini> needs none.  It installs as L</install> does,
with a lock on F<.lock> in C<$lib>, because every worker shares the lib.  The
lock is inside the lib, because the directory above it can be one that the
agent can write too, such as the workspace.  Dies as L</run> does.

Returns a list of Str, the modules that it installed, each with its version
in the syntax of cpm when F<dist.ini> asks for one.  The list is empty when
nothing was missing.

    my @installed = App::Clod::Deps::install_needed( $lib, $checkout, $agent_lib );

=cut

sub install_needed ( $lib, $checkout, @seen ) {
    return if !-e "$checkout/dist.ini";
    my $dir   = Mojo::File->new("$lib")->make_path;
    my $lock  = Mutex::Flock->new( path => $dir->child('.lock')->to_string );
    my @libs  = ( @seen, $lib );
    my @build = authordeps( $checkout, @libs );
    $lock->synchronize( sub { install( $lib, @build ) } ) if @build;

    # The @INC of a perl with only @libs on PERL5LIB, as perl builds it from Config.
    my @inc = ( lib_dirs(@libs), grep { defined && $_ ne q{} } @Config::Config{qw{sitearchexp sitelibexp vendorarchexp vendorlibexp archlibexp privlibexp}} );
    my @run = grep { local ($_) = $_; !Module::Metadata->find_module_by_name( $_, \@inc ) } listdeps( $checkout, @libs );
    $lock->synchronize( sub { install( $lib, @run ) } ) if @run;
    return ( @build, @run );
}

=func perl_floor

C<($checkout)>.  The floor of the distribution in C<$checkout>: the perl that
its runtime requires in F<prereqs.yml>, where the standards write it, such as
C<5.040>.

Returns a L<version> object, or nothing when there is no F<prereqs.yml>, or
it names no perl.  Dies when F<prereqs.yml> does not parse, or its perl is no
version.

    my $floor = App::Clod::Deps::perl_floor($checkout);

=cut

sub perl_floor ($checkout) {
    my $file = Mojo::File->new( "$checkout", 'prereqs.yml' );
    return if !-e $file;
    my $prereqs  = YAML::XS::LoadFile("$file");
    my $requires = ref $prereqs eq 'HASH' && ref $prereqs->{runtime} eq 'HASH' ? $prereqs->{runtime}{requires} : undef;
    my $perl     = ref $requires eq 'HASH'                                     ? $requires->{perl}             : undef;
    return if !defined $perl;
    my $floor = eval { version->parse("$perl") };
    die "$file requires the perl $perl, which is no version\n" if !defined $floor;
    return $floor;
}

=func own_series

C<($floor)>.  Whether the version C<$floor> is of the series of this perl, such
as C<5.044> when this perl is 5.44.1.  Then the C<PATH> has a perl of the floor
already, and no perl needs to be built for it.

Returns Bool.

    my $none = App::Clod::Deps::own_series( App::Clod::Deps::perl_floor($checkout) );

=cut

sub own_series ($floor) { return series($floor) == series($^V) }

=func series_floor

C<($v)>.  The series of the version C<$v>, written as a floor, such as
C<5.014> for C<5.014001> and for C<v5.14.4>.  So two floors of one series give
one name.

Returns Str.

    my $series = App::Clod::Deps::series_floor( App::Clod::Deps::perl_floor($checkout) );

=cut

sub series_floor ($v) { return sprintf '5.%03d', series($v) }

=func found_perl

C<($root, $floor)>.  The perl of the series of the version C<$floor> that the
perlbrew root C<$root> has, with no lock and no build.  So a caller can ask
while L</build_perl> builds another perl there.  For the same reason, it can
find a perl that perlbrew installs at that moment, before the install ends.

Returns Str or nothing: the name of the perl in the root, such as
C<perl-5.40.5>, or nothing when the root has none of that series, or no
F<perls> directory.

    my $name = App::Clod::Deps::found_perl( $root, '5.040' );

=cut

sub found_perl ( $root, $floor ) {
    my $want = perl_re($floor);
    my ($have) = grep { m{\A $want \z} } map { local ($_) = $_; $_->basename } Mojo::File->new( "$root", 'perls' )->list( { dir => 1 } )->each;
    return if !defined $have;
    return $have;
}

=func build_perl

C<($root, $floor)>.  A perl of the series of the version C<$floor>, such as
5.40 for C<5.040>, in the perlbrew root C<$root>.  When the root has none, as
L</found_perl> looks under the lock, it builds the newest one that C<perlbrew available> offers, with no tests.  The
build gets its own archname, the archname of this perl with C<-floor> after
it.  A perl loads the modules with C code of a local lib on C<PERL5LIB> from
the directory of its archname there, and each local lib of a run holds such modules for this perl, which
another perl cannot load.  perlbrew runs with
C<PERLBREW_ROOT> and none of the variables of local::lib.  It builds with
C<umask 0027>, so the group of the root may read the perl and not change it,
with a lock on F<.lock> in C<$root>, because every worker shares the root.

Returns Str, the name of the perl in the root, such as C<perl-5.40.5>, or
nothing when this perl is of that series, as L</own_series> says, because then
the C<PATH> has a perl of the floor already.  Dies when perlbrew offers no perl of the series, and as
L</run> does when perlbrew fails.

    my $name = App::Clod::Deps::build_perl( $root, App::Clod::Deps::perl_floor($checkout) );

=cut

sub build_perl ( $root, $floor ) {
    return if own_series($floor);
    my $env = perlbrew_env($root);
    my ($built) = in_root(
        $root,
        sub {
            my $have = found_perl( $root, $floor );
            return $have if defined $have;
            run( { env => $env }, @PERLBREW, 'init' );
            my ($name) = run( { env => $env }, @PERLBREW, 'available' ) =~ perl_re($floor);
            die 'perlbrew offers no perl 5.' . series($floor) . "\n" if !defined $name;
            run( { env => $env, timeout => $PERL_TIMEOUT }, @PERLBREW, qw{install --notest}, $name, '-D', "archname=$Config::Config{archname}-floor" );
            return $name;
        }
    );
    return $built;
}

=func install_floor

C<($root, $name, $checkout, @libs)>.  Installs into the perl C<$name> of the
perlbrew root C<$root> each module that the distribution in C<$checkout>
needs, as L</listdeps> names it with C<@libs>, and that the perl cannot load
with no C<PERL5LIB>.  The perl runs the F<cpanm> of the root, with no tests,
and C<perlbrew install-cpanm> fetches it when the root lacks it.  Both run as
L</build_perl> runs perlbrew, with the same lock and umask.  A checkout with no
F<dist.ini> needs none.

Returns a list of Str, the modules that it installed, empty when the perl
lacked none.  Dies as L</run> does.

    my @installed = App::Clod::Deps::install_floor( $root, 'perl-5.40.5', $checkout, $agent_lib, $harness_lib );

=cut

sub install_floor ( $root, $name, $checkout, @libs ) {
    return if !-e "$checkout/dist.ini";
    my $env     = perlbrew_env($root);
    my $perl    = Mojo::File->new( "$root", 'perls', $name, qw{bin perl} )->to_string;
    my @inc     = split m{\n}, run( { env => $env }, $perl, '-e', 'print join qq{\n}, @INC' );
    my @missing = grep { local ($_) = $_; !Module::Metadata->find_module_by_name( $_, \@inc ) } listdeps( $checkout, @libs );
    return if !@missing;
    my $cpanm = Mojo::File->new( "$root", qw{bin cpanm} );
    in_root(
        $root,
        sub {
            run( { env => $env }, @PERLBREW, 'install-cpanm' ) if !-e $cpanm;
            run( { env => $env, timeout => $PERL_TIMEOUT }, $perl, "$cpanm", '--notest', @missing );
        }
    );
    return @missing;
}

=func install_programs

C<($lib)>.  Puts each program of F<share/agent-bin>, such as F<clod-cpm>, in
the F<bin> of the agent lib C<$lib>, for its group to read and run, and replaces what is
there.

Returns nothing.

    App::Clod::Deps::install_programs($lib) if App::Clod::Deps::stale_programs($lib);

=cut

sub install_programs ($lib) {
    my $bin = Mojo::File->new( "$lib", 'bin' )->make_path;
    for my $program ( App::Clod::share_dir()->child('agent-bin')->list->each ) {
        $program->copy_to( $bin->child( $program->basename ) )->chmod( oct '0750' );
    }
    return;
}

=func stale_programs

C<($lib)>.  The names of the programs of F<share/agent-bin> that the bin of
the agent lib C<$lib> lacks, or has another version of.

Returns a list of Str, empty when the bin is up to date.

    my @stale = App::Clod::Deps::stale_programs($lib);

=cut

sub stale_programs ($lib) {
    my $bin = Mojo::File->new( "$lib", 'bin' );
    return map { local ($_) = $_; $_->basename } grep {
        local ($_) = $_;
        my $there = $bin->child( $_->basename );
        !-e $there || $there->slurp ne $_->slurp
    } App::Clod::share_dir()->child('agent-bin')->list->each;
}

=func policies

C<(@profiles)>, the texts of F<.perlcriticrc> files.  The module of each policy
that a profile turns on, sorted and once each.  Config::Tiny reads a profile,
as Perl::Critic does, and each section names a policy,
which C<policy_long_name> of L<Perl::Critic::Utils> turns into its module, a
short name too.  A section C<[-X]> turns X off.  Dies with the error of
Config::Tiny when a profile does not parse.

Returns a list of Str, the names of the modules of the policies.

    my @policies = App::Clod::Deps::policies( Mojo::File->new('.perlcriticrc')->slurp );

=cut

sub policies (@profiles) {
    my %on;
    for my $text (@profiles) {
        my $ini = Config::Tiny->read_string($text) // die 'A critic profile does not parse: ' . Config::Tiny->errstr . "\n";
        foreach my $policy ( grep { $_ ne q{_} && !m{\A-} } keys %$ini ) {
            $on{ Perl::Critic::Utils::policy_long_name($policy) } = 1;
        }
    }
    my @policies = sort keys %on;
    return @policies;
}

=func missing

C<($lib, @modules)>.  The modules of C<@modules> that the local lib C<$lib>
does not have a file of, in its directory for this architecture or in the one
for every architecture.

Returns a list of Str, in the order of C<@modules>.

    my @missing = App::Clod::Deps::missing( $lib, @App::Clod::Deps::TOOLS );

=cut

sub missing ( $lib, @modules ) {
    my @dirs = lib_dirs($lib);
    return grep { local ($_) = $_; !Module::Metadata->find_module_by_name( $_, \@dirs ) } @modules;
}

=func outdated

C<($lib)>.  The modules in the local lib C<$lib> that CPAN has a newer release
of, each a hash with C<module>, C<version>, the one installed, C<latest>, and
C<dist>, the path of the release on CPAN.  The modules of the core of the perl
are not in it.

Returns ArrayRef[HashRef], empty when every module is current.  Dies as
L</run> does when C<cpan-outdated> fails.

    my $outdated = App::Clod::Deps::outdated($lib);

=cut

sub outdated ($lib) {
    my @lines = split m{\n}, run( {}, @OUTDATED, '-L', "$lib", qw{--exclude-core --verbose} );
    return [ map { my ( $module, $version, $latest, $dist ) = split; { module => $module, version => $version, latest => $latest, dist => $dist } } grep { m{\S} } @lines ];
}

=func upgrade

C<($lib)>.  Installs the newest release of each module that L</outdated> finds
in C<$lib>, and returns what it found.

Returns ArrayRef[HashRef], as L</outdated> returns it.  Dies as L</outdated>
and L</install> do.

    my $upgraded = App::Clod::Deps::upgrade($lib);

=cut

sub upgrade ($lib) {
    my $outdated = outdated($lib);
    install( $lib, map { "$_->{module}~$_->{latest}" } @$outdated );
    return $outdated;
}

=func run

C<(\%how, @cmd)>.  Runs C<@cmd>, and returns what it printed.  Dies with what
it printed on its standard error if it fails.  C<%how> can have:

=over

=item dir

The directory to run it in.

=item env

The whole environment of the command, a hash reference, in place of the one
of this process.

=item timeout

Seconds.  A command that runs longer is killed, and fails.

=item merge

True to take its standard error into what it printed, so the result, and the
error it dies with, have both, in the order that it printed them.

=item stdin

What the command reads on its standard input, a string.  Default none.

=item exits

The exit statuses that are success, a list reference.  Default C<[0]>.  So a
command whose status says what it found, such as perlcritic, which exits 2
when it reports a violation, is not taken for one that failed.

=back

Returns Str, what the command printed on its standard output.

    my $out = App::Clod::Deps::run( { dir => $checkout, timeout => 600 }, 'dzil', 'listdeps' );

=cut

sub run ( $how, @cmd ) {
    my ( $out, $err ) = ( q{}, q{} );
    my @init = ( $how->{dir} || $how->{env} )
      ? (
        init => sub {
            if ( $how->{dir} ) { chdir $how->{dir} or die "chdir $how->{dir}: $!\n" }

            # init runs in the child before the exec, where a local would be undone first.
            %ENV = %{ $how->{env} } if $how->{env};    ## no critic (Variables::RequireLocalizedPunctuationVars)
        }
      )
      : ();
    my @out  = $how->{merge}   ? ( '>&', \$out )                          : ( '>', \$out, '2>', \$err );
    my @time = $how->{timeout} ? ( IPC::Run::timeout( $how->{timeout} ) ) : ();
    my $in   = $how->{stdin};
    my $ran  = eval { IPC::Run::run( \@cmd, @init, '<', \$in, @out, @time ); 1 };
    my $exit = $? >> 8;
    my $ok   = $ran && List::Util::any { $_ == $exit } @{ $how->{exits} // [0] };
    my $said = $how->{merge} ? $out : $err;
    die "@cmd: " . ( $said ne q{} ? $said : $@ || 'failed' ) . "\n" if !$ok;
    return $out;
}

1;

=head1 SYNOPSIS

=for test_synopsis my ( $lib, $checkout );

    use App::Clod::Deps ();

    App::Clod::Deps::install_deps( $lib, $checkout );
    my $outdated = App::Clod::Deps::outdated($lib);
    App::Clod::Deps::upgrade($lib);

=head1 DESCRIPTION

The modules that the bot needs come from CPAN into the perl of the host, which
root owns.  So the bot cannot upgrade them.  With C<local_lib> in
F<clod.conf>, they go into a local lib that the service user owns as well,
which comes first on the C<PERL5LIB> of the units.  Then the bot can install
what a new version of itself needs, and upgrade what has a newer release, with
no sudo.  The command C<clod deps> runs these from the shell, and the
dashboard runs them from its Update button.

cpm installs a module into a local lib even when the perl has it already, so
the local lib holds a copy of every module, and an upgrade there wins.

=cut
