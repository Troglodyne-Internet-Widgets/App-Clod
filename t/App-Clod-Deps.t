#!perl
use 5.040;
no autovivification;
use warnings FATAL => 'all';
use re '/aasx';
use Test2::V0;
use Test2::Plugin::NoWarnings;
use FindBin::libs;
use Config     ();
use File::Temp ();
use Mojo::File ();

use App::Clod();
use App::Clod::Deps();

my $tmp = Mojo::File->new( File::Temp->newdir( CLEANUP => 1 )->dirname )->child("clod-deps-$$")->make_path;
END { $tmp->remove_tree if $tmp }

# A stand-in for a program: it appends its directory and arguments to a log,
# and prints $out.
sub fake ( $name, $out, $exit = 0 ) {
    my $bin = $tmp->child($name);
    $bin->spew(qq{#!/bin/sh\necho "\$(pwd) \$*" >> '$tmp/$name.log'\nprintf '%s' '$out'\nexit $exit\n});
    chmod 0755, "$bin" or die "chmod $bin: $!";
    return "$bin";
}

sub logged ($name) {
    my $log = $tmp->child("$name.log");
    return [] if !-e $log;
    my @lines = split m{\n}, $log->slurp;
    $log->remove;
    return \@lines;
}

my $checkout = $tmp->child('checkout')->make_path;
local @App::Clod::Deps::DZIL     = fake( 'dzil',          "Mojolicious\nperl\nTry::Tiny\n" );
local @App::Clod::Deps::CPM      = fake( 'cpm',           q{} );
local @App::Clod::Deps::OUTDATED = fake( 'cpan-outdated', "Try::Tiny                      0.30    0.32    E/ET/ETHER/Try-Tiny-0.32.tar.gz\n" );

subtest listdeps => sub {
    is( [ App::Clod::Deps::listdeps($checkout) ], [qw{Mojolicious Try::Tiny}], 'the modules that dzil lists, without perl' );
    is( logged('dzil'),                           ["$checkout listdeps"],      'which it asks in the checkout' );
};

subtest authordeps => sub {
    local @App::Clod::Deps::DZIL = fake( 'dzil-authordeps', "Pod::Weaver::Section::Blurbs = 0.004\nDist::Zilla::Plugin::Git = 0\n" );
    is( [ App::Clod::Deps::authordeps($checkout) ], [qw{Pod::Weaver::Section::Blurbs~0.004 Dist::Zilla::Plugin::Git}], 'what dzil needs to build, with the version that dist.ini asks for, in the syntax of cpm' );
    is( logged('dzil-authordeps'),                  ["$checkout authordeps --versions"],                               'which it asks in the checkout' );
};

subtest install_deps => sub {
    App::Clod::Deps::install_deps( '/bogus/lib', $checkout );
    is( logged('dzil'), [ "$checkout authordeps --versions", "$checkout listdeps" ], 'it asks what dzil needs before it asks dzil to list the prerequisites' );
    my $cpm = logged('cpm');
    is( scalar @$cpm, 2, 'and installs each list, with a cpm each' );
    like( $cpm->[1], qr{\ -L\ /bogus/lib\ Mojolicious\ Try::Tiny\z}, 'the prerequisites last' );
};

subtest install => sub {
    App::Clod::Deps::install( '/bogus/lib', qw{Mojolicious Try::Tiny} );
    my $cpm = logged('cpm');
    is( scalar @$cpm, 1, 'one cpm' );
    like( $cpm->[0], qr{\ install\ --without-test\ },                'installs them with no tests' );
    like( $cpm->[0], qr{\ -L\ /bogus/lib\ Mojolicious\ Try::Tiny\z}, 'into the local lib' );
    App::Clod::Deps::install('/bogus/lib');
    is( logged('cpm'), [], 'and no module runs no cpm' );
};

# A cpm that logs its arguments, and fails as cpm does with $failure, unless
# the mirror of its resolver is $mirror.
sub cpm_failing ( $failure, $mirror = 'https://bogus.test.test/' ) {
    my $bin = $tmp->child('cpm-failing');
    $bin->spew(<<~"SH")->chmod( oct '0755' );
        #!/bin/sh
        echo "\$*" >> '$tmp/cpm.log'
        case " \$* " in *",$mirror "*) exit 0 ;; esac
        echo 'FAIL $failure Foo-1.0' >&2
        exit 1
        SH
    return "$bin";
}

subtest 'install from another mirror' => sub {
    my @retries = map { "install --without-test -L /bogus/lib --resolver $_ Foo~1.0" } @App::Clod::Deps::RETRIES;
    is( scalar @retries, 2, 'it has two mirrors to try after the first' );

    local @App::Clod::Deps::CPM = cpm_failing( 'fetch', 'https://www.cpan.org/' );
    App::Clod::Deps::install( '/bogus/lib', 'Foo~1.0' );
    my $cpm = logged('cpm');
    is( [ @$cpm[ 1 .. $#$cpm ] ], [ $retries[0] ], 'a distribution that the mirror of cpm does not have yet comes from www.cpan.org, with the version of the index, and nothing more' );

    local @App::Clod::Deps::CPM = cpm_failing( 'fetch', 'https://backpan.perl.org/' );
    App::Clod::Deps::install( '/bogus/lib', 'Foo~1.0' );
    $cpm = logged('cpm');
    is( [ @$cpm[ 1 .. $#$cpm ] ], \@retries, 'and one that www.cpan.org does not have either comes from BackPAN after it' );

    local @App::Clod::Deps::CPM = cpm_failing('fetch');
    like( dies { App::Clod::Deps::install( '/bogus/lib', 'Foo~1.0' ) }, qr{FAIL\ fetch\ Foo-1[.]0}, 'one that no mirror has dies' );
    is( scalar @{ logged('cpm') }, 3, 'after it tried each of them once' );

    local @App::Clod::Deps::CPM = cpm_failing('install');
    like( dies { App::Clod::Deps::install( '/bogus/lib', 'Foo~1.0' ) }, qr{FAIL\ install\ Foo-1[.]0}, 'a distribution that fails to build dies' );
    is( scalar @{ logged('cpm') }, 1, 'with one cpm, because every mirror has the same distribution' );
};

# A stand-in for dzil that answers authordeps and listdeps each with its own
# text, and logs the PERL5LIB that it ran with after its arguments.
sub fake_dzil ( $authordeps, $listdeps ) {
    my $bin = $tmp->child('dzil-both');
    $bin->spew(qq{#!/bin/sh\necho "\$(pwd) \$* PERL5LIB=\$PERL5LIB" >> '$tmp/dzil-both.log'\nif [ "\$1" = authordeps ]; then printf '%s' '$authordeps'; else printf '%s' '$listdeps'; fi\n});
    chmod 0755, "$bin" or die "chmod $bin: $!";
    return "$bin";
}

subtest install_needed => sub {
    my $lib     = $tmp->child('harness-lib');
    my $already = $lib->child(qw{lib perl5 Already})->make_path;
    $already->child('There.pm')->spew("package Already::There;\n1;\n");
    my $agent     = $tmp->child('agent-lib');
    my $agent_has = $agent->child(qw{lib perl5 Agent})->make_path;
    $agent_has->child('Has.pm')->spew("package Agent::Has;\n1;\n");
    my $worker      = $tmp->child(qw{worker-lib lib perl5});
    my $worker_only = $worker->child('Worker')->make_path;
    $worker_only->child('Only.pm')->spew("package Worker::Only;\n1;\n");
    local @App::Clod::Deps::DZIL = fake_dzil( "Some::Plugin = 0.004\n", "Carp\nAlready::There\nAgent::Has\nWorker::Only\nNot::Installed::Anywhere\nperl\n" );
    local $ENV{PERL5LIB}         = "$worker";
    local @INC                   = ( @INC, "$worker" );

    is( [ App::Clod::Deps::install_needed( $lib, $checkout, $agent ) ], [], 'a checkout with no dist.ini needs nothing' );
    is( logged('dzil-both'),                                            [], 'and asks dzil nothing' );

    $checkout->child('dist.ini')->spew("name = Bogus\n");
    is(
        [ App::Clod::Deps::install_needed( $lib, $checkout, $agent ) ],
        [qw{Some::Plugin~0.004 Worker::Only Not::Installed::Anywhere}],
        'with one, what dzil cannot load to build is installed, and then each module that neither the libs nor the perl has, though the worker has one of them'
    );
    is(
        logged('dzil-both'),
        [ "$checkout authordeps --versions --missing PERL5LIB=$agent/lib/perl5:$lib/lib/perl5", "$checkout listdeps PERL5LIB=$agent/lib/perl5:$lib/lib/perl5" ],
        'dzil asks what is missing to build before it lists the prerequisites, each time with the libs that the reader has, in order, and not the PERL5LIB of the worker, which the agent cannot read'
    );
    like( logged('cpm'), [ qr{\ -L\ \Q$lib\E\ Some::Plugin~0[.]004\z}, qr{\ -L\ \Q$lib\E\ Worker::Only\ Not::Installed::Anywhere\z} ], 'into the lib, the plugins first' );
    ok( -e $lib->child('.lock'), 'under a lock inside the lib, which every worker shares' );

    local @App::Clod::Deps::DZIL = fake_dzil( q{}, "Carp\nAlready::There\nAgent::Has\n" );
    is( [ App::Clod::Deps::install_needed( $lib, $checkout, $agent ) ], [], 'and with everything there, nothing is' );
    is( logged('cpm'),                                                  [], 'and cpm does not run' );
    logged('dzil-both');
    is( [ App::Clod::Deps::install_needed( $lib, $checkout ) ], ['Agent::Has'],                                                      'but a reader with only the lib lacks what the other lib has' );
    is( logged('dzil-both')->[0],                               "$checkout authordeps --versions --missing PERL5LIB=$lib/lib/perl5", 'and dzil runs with only that lib' );
    logged('cpm');
    $checkout->child('dist.ini')->remove;
};

subtest outdated => sub {
    is( App::Clod::Deps::outdated('/bogus/lib'), [ { module => 'Try::Tiny', version => '0.30', latest => '0.32', dist => 'E/ET/ETHER/Try-Tiny-0.32.tar.gz' } ], 'each line of cpan-outdated, as a hash' );
    like( logged('cpan-outdated')->[0], qr{\ -L\ /bogus/lib\ --exclude-core\ --verbose\z}, 'about the local lib, without the core of the perl' );
};

subtest upgrade => sub {
    is( [ map { $_->{module} } @{ App::Clod::Deps::upgrade('/bogus/lib') } ], ['Try::Tiny'], 'an upgrade says what it found' );
    like( logged('cpm')->[0], qr{\ -L\ /bogus/lib\ Try::Tiny~0\.32\z}, 'and installs its newest release' );
    logged('cpan-outdated');

    local @App::Clod::Deps::OUTDATED = fake( 'cpan-outdated', q{} );
    is( App::Clod::Deps::upgrade('/bogus/lib'), [], 'with nothing outdated, it finds nothing' );
    is( logged('cpm'),                          [], 'and installs nothing' );
};

subtest policies => sub {
    my $profile = "severity = 1\n\n[Variables::RequireNoAutovivification]\n\n[ProhibitPipeOpen]\nmax = 1\n\n[-Subroutines::ProhibitExplicitReturnUndef]\n";
    is(
        [ App::Clod::Deps::policies( $profile, "[ProhibitPipeOpen]\n" ) ],
        [qw{Perl::Critic::Policy::ProhibitPipeOpen Perl::Critic::Policy::Variables::RequireNoAutovivification}],
        'each policy that a profile turns on, a short name too, once each, and none that it turns off'
    );
    like( dies { App::Clod::Deps::policies("[Variables::RequireNoAutovivification\n") }, qr/\AA\ critic\ profile\ does\ not\ parse:\ /, 'and a profile that does not parse dies, and says so' );
};

subtest missing => sub {
    my $lib = $tmp->child('agent-lib');
    my $dir = $lib->child(qw{lib perl5 Perl Critic})->make_path;
    $dir->child('Policy.pm')->spew("1;\n");
    my $arch = $lib->child( qw{lib perl5}, $Config::Config{archname}, 'Devel' )->make_path;
    $arch->child('NYTProf.pm')->spew("1;\n");
    is( [ App::Clod::Deps::missing( "$lib", qw{Perl::Critic::Policy Devel::NYTProf Perl::Tidy} ) ], ['Perl::Tidy'], 'what the lib has no file of, where a module with C code is in the directory of the architecture' );
};

subtest install_programs => sub {
    my $lib = $tmp->child('programs-lib');
    is( [ App::Clod::Deps::stale_programs("$lib") ], [qw{clod-cpm clod-skill-edits clod-wait-leftovers}], 'an agent lib without the programs lacks each of them' );
    App::Clod::Deps::install_programs("$lib");
    is( [ App::Clod::Deps::stale_programs("$lib") ], [], 'and has them once they are installed' );
    my $cpm = $lib->child(qw{bin clod-cpm});
    is( sprintf( '%04o', $cpm->stat->mode & oct '7777' ), '0750', 'clod-cpm goes into the bin of the agent lib, for its group to run and not to change' );
    $cpm->spew("#!/bin/sh\n");
    is( [ App::Clod::Deps::stale_programs("$lib") ], ['clod-cpm'], 'and lacks one again when it is another version' );
    App::Clod::Deps::install_programs("$lib");

    # A cpm that prints what it was asked, on the PATH of clod-cpm.
    my $fake = $tmp->child('fake-cpm')->make_path;
    $fake->child('cpm')->spew(qq{#!/bin/sh\nprintf '%s ' "\$@"\n})->chmod( oct '0755' );
    my $own = $tmp->child('own-lib');
    my @env = ( qw{/usr/bin/env -u CLOD_OWN_LIB}, "PATH=$fake:$ENV{PATH}" );
    IPC::Run::run( [ @env, "CLOD_OWN_LIB=$own", "$cpm", 'Test::Module' ], \undef, \my $out, \my $err );
    is( [ $out, -d $own ], [ "install --without-test -L $own Test::Module ", 1 ], 'which makes the own lib, and installs into it' ) or diag $err;

    # A cpm that fails unless its resolver fetches from BackPAN.
    $fake->child('cpm')->spew(qq{#!/bin/sh\nprintf '%s ' "\$@"\ncase " \$* " in *",https://backpan.perl.org/ "*) exit 0 ;; esac\nexit 1\n});
    my ( $again, $again_err );
    ok( IPC::Run::run( [ @env, "CLOD_OWN_LIB=$own", "$cpm", 'Test::Module' ], \undef, \$again, \$again_err ), 'a cpm that fails runs again, and succeeds' ) or diag $again_err;
    is(
        $again,
        join( q{}, "install --without-test -L $own Test::Module ", map { "install --without-test -L $own --resolver $_ Test::Module " } @App::Clod::Deps::RETRIES ),
        'with the tarballs from www.cpan.org, and then BackPAN, as install does'
    );
    ok( !IPC::Run::run( [ @env, "$cpm", 'Test::Module' ], \undef, \my $none, \my $why ), 'and refuses with no own lib to install into' );
    like( $why, qr/names\ no\ own\ lib/, 'and says so' );
};

subtest 'install, readable by its group and no more' => sub {
    my $lib  = $tmp->child('umask-lib');
    my $made = $tmp->child('cpm-made');
    local @App::Clod::Deps::CPM = ( '/bin/sh', '-c', qq{touch '$made'; mkdir -p '$made.d'}, 'cpm' );
    my $worker = oct '0007';
    my $before = umask $worker;
    App::Clod::Deps::install( "$lib", 'Foo' );
    is( umask, $worker, 'it puts back the umask of the worker' );
    umask $before;
    my $perms = oct '0777';
    is( sprintf( '%04o', ( stat $made )[2] & $perms ),     '0640', 'what it installs, the group may read and not change' );
    is( sprintf( '%04o', ( stat "$made.d" )[2] & $perms ), '0750', 'and enter, in a directory' );
};

subtest perl_floor => sub {
    my $dist = $tmp->child('floor-dist')->make_path;
    is( [ App::Clod::Deps::perl_floor($dist) ], [], 'a distribution with no prereqs.yml has no floor' );
    $dist->child('prereqs.yml')->spew("runtime:\n  requires:\n    Foo: '1'\n");
    is( [ App::Clod::Deps::perl_floor($dist) ], [], 'nor one whose prereqs.yml names no perl' );
    $dist->child('prereqs.yml')->spew("runtime:\n  requires:\n    perl: '5.040'\n");
    is( App::Clod::Deps::perl_floor($dist)->normal, 'v5.40.0', 'the perl that the runtime requires in prereqs.yml is the floor, as the standards write it' );
    $dist->child('prereqs.yml')->spew("runtime:\n  requires:\n    perl: 'five'\n");
    like( dies { App::Clod::Deps::perl_floor($dist) }, qr{five}, 'and a perl that is no version dies' );
};

# A stand-in for perlbrew: it logs its arguments and PERLBREW_ROOT, answers
# available as perlbrew does, and makes the perl that install names, a perl
# that prints the @INC of $inc and logs anything else that it runs.
sub fake_perlbrew ( $inc = '/bogus/inc' ) {
    my $perl = $tmp->child('floor-perl');
    $perl->spew(qq{#!/bin/sh\nif [ "\$1" = -e ]; then printf '%s' '$inc'; else echo "\$* PERL5LIB=\$PERL5LIB" >> '$tmp/floor-perl.log'; fi\n})->chmod( oct '0755' );
    my $bin = $tmp->child('perlbrew');
    $bin->spew(<<~"SH")->chmod( oct '0755' );
        #!/bin/sh
        echo "\$* PERLBREW_ROOT=\$PERLBREW_ROOT PERL5LIB=\$PERL5LIB" >> '$tmp/perlbrew.log'
        case "\$1" in
        available) printf '# perl\n   perl-5.44.0   \ni  perl-5.42.3   \n   perl-5.40.5   \n    perl-5.8.9\n' ;;
        install-cpanm) mkdir -p "\$PERLBREW_ROOT/bin"; touch "\$PERLBREW_ROOT/bin/cpanm" ;;
        install)
            mkdir -p "\$PERLBREW_ROOT/perls/\$3/bin"
            cp '$perl' "\$PERLBREW_ROOT/perls/\$3/bin/perl" ;;
        esac
        SH
    return "$bin";
}

subtest own_series => sub {
    my ($this) = sprintf( '%vd', $^V ) =~ m{\A5[.](\d+)};
    ok( App::Clod::Deps::own_series( sprintf '5.%03d',    $this ),     'a floor of the series of this perl is its own series' );
    ok( App::Clod::Deps::own_series( sprintf '5.%03d999', $this ),     'and so is one at the end of that series' );
    ok( !App::Clod::Deps::own_series( sprintf '5.%03d',   $this - 2 ), 'and a floor of the series before it is not' );
    ok( !App::Clod::Deps::own_series( sprintf '5.%03d',   $this + 2 ), 'nor one of the series after it' );
};

subtest series_floor => sub {
    is( App::Clod::Deps::series_floor('5.014'),    '5.014', 'a floor names its series' );
    is( App::Clod::Deps::series_floor('5.014004'), '5.014', 'and a floor with a patch level names the same series' );
    is( App::Clod::Deps::series_floor('v5.14.4'),  '5.014', 'as does the same version, written with dots' );
    is( App::Clod::Deps::series_floor('5.020'),    '5.020', 'and another series is another name' );
};

subtest found_perl => sub {
    my $root = $tmp->child('found-root');
    is( [ App::Clod::Deps::found_perl( "$root", '5.040' ) ], [], 'a root that is not there has no perl' );
    $root->child(qw{perls perl-5.40.5})->make_path;
    $root->child(qw{perls perl-5.4.1})->make_path;
    $root->child(qw{perls perl-5.400.1})->make_path;
    $root->child(qw{perls perl-5.30.1-old})->make_path;
    is( [ App::Clod::Deps::found_perl( "$root", '5.040' ) ], ['perl-5.40.5'], 'a root finds its perl of the series of the floor' );
    is( [ App::Clod::Deps::found_perl( "$root", '5.004' ) ], ['perl-5.4.1'],  'and of another series, which is not a prefix of one that it has' );
    is( [ App::Clod::Deps::found_perl( "$root", '5.030' ) ], [],              'and nothing of a series that it lacks, though another name has its number' );
    ok( !-e $root->child('.lock'), 'with no lock, so that it does not wait for a build' );
    is( logged('perlbrew'), [], 'and with no perlbrew' );
};

subtest build_perl => sub {
    local @App::Clod::Deps::PERLBREW = fake_perlbrew();
    local $ENV{PERL5LIB} = '/bogus/worker-lib';
    my $root = $tmp->child('perlbrew-root');
    my ($this) = sprintf( '%vd', $^V ) =~ m{\A5[.](\d+)};
    is( [ App::Clod::Deps::build_perl( "$root", version->parse( sprintf '5.%03d', $this ) ) ], [], 'a floor of the series of this perl needs no build' );
    is( logged('perlbrew'),                                                                    [], 'and runs no perlbrew' );

    my $worker = oct '0002';
    my $before = umask $worker;
    is( App::Clod::Deps::build_perl( "$root", version->parse('5.040') ), 'perl-5.40.5', 'another floor gets the newest perl of its series that perlbrew offers' );
    is( umask,                                                           $worker,       'and puts back the umask of the worker' );
    umask $before;
    is(
        logged('perlbrew'),
        [ "init PERLBREW_ROOT=$root PERL5LIB=", "available PERLBREW_ROOT=$root PERL5LIB=", "install --notest perl-5.40.5 -D archname=$Config::Config{archname}-floor PERLBREW_ROOT=$root PERL5LIB=" ],
        'built in the root, with none of the modules of the worker, and with an archname of its own, so that it loads no module that this perl built from a lib on PERL5LIB'
    );
    is( sprintf( '%04o', ( stat $root->child(qw{perls perl-5.40.5}) )[2] & oct '0777' ), '0750', 'which the group may read and not change' );

    is( App::Clod::Deps::build_perl( "$root", version->parse('5.040') ), 'perl-5.40.5', 'a perl of the series that the root has already' );
    is( logged('perlbrew'),                                              [],            'is not built again' );

    like( dies { App::Clod::Deps::build_perl( "$root", version->parse('5.030') ) }, qr{perlbrew\ offers\ no\ perl\ 5[.]30\b}, 'a series that perlbrew does not offer dies' );
    logged('perlbrew');
};

subtest install_floor => sub {
    my $inc = $tmp->child('floor-inc');
    my $try = $inc->child('Try')->make_path;
    $try->child('Tiny.pm')->spew("package Try::Tiny;\n1;\n");
    local @App::Clod::Deps::PERLBREW = fake_perlbrew("$inc");
    local $ENV{PERL5LIB} = '/bogus/worker-lib';
    my $root = $tmp->child('install-floor-root');
    App::Clod::Deps::build_perl( "$root", version->parse('5.040') );
    logged('perlbrew');
    my $dist = $tmp->child('install-floor-dist')->make_path;
    is( [ App::Clod::Deps::install_floor( "$root", 'perl-5.40.5', $dist ) ], [], 'a checkout with no dist.ini needs nothing' );
    $dist->child('dist.ini')->spew("name = Foo\n");

    is( [ App::Clod::Deps::install_floor( "$root", 'perl-5.40.5', $dist, '/bogus/agent-lib' ) ], ['Mojolicious'],                                    'it installs what dzil lists and that perl lacks' );
    is( logged('dzil'),                                                                          ["$dist listdeps"],                                 'as dzil lists it' );
    is( logged('perlbrew'),                                                                      ["install-cpanm PERLBREW_ROOT=$root PERL5LIB="],    'with the cpanm of perlbrew, which it fetches into the root' );
    is( logged('floor-perl'),                                                                    ["$root/bin/cpanm --notest Mojolicious PERL5LIB="], 'run by that perl, with none of the modules of the worker' );

    App::Clod::Deps::install_floor( "$root", 'perl-5.40.5', $dist );
    is( logged('perlbrew'), [], 'a root that has cpanm does not fetch it again' );
    logged('dzil');
    logged('floor-perl');
};

subtest run => sub {
    local @App::Clod::Deps::CPM = fake( 'cpm', q{}, 1 );
    my $error = dies { App::Clod::Deps::install( '/bogus/lib', 'Foo' ) };
    like( $error, qr{/cpm\ install\ },    'a program that fails dies, and names the command' );
    like( $error, qr{\ Foo:\ failed\n\z}, 'with its arguments, on one line' );

    my @say = ( '/bin/sh', '-c', 'echo "out $CLOD_TEST_ENV"; echo err >&2; exit "$1"', 'sh' );
    local $ENV{CLOD_TEST_ENV} = 'inherited';
    is( App::Clod::Deps::run( { merge => 1 }, @say, 0 ), "out inherited\nerr\n", 'with merge, the output has its standard error too' );
    like( dies { App::Clod::Deps::run( { merge => 1 }, @say, 3 ) }, qr{:\ out\ inherited\nerr\n}, 'and so does the error when it fails' );
    is( App::Clod::Deps::run( { env   => { PATH => $ENV{PATH} } }, @say, 0 ), "out \n",          'with env, it runs with that environment, and no other' );
    is( App::Clod::Deps::run( { exits => [ 0, 2 ] },               @say, 2 ), "out inherited\n", 'with exits, a status among them is success' );
    like( dies { App::Clod::Deps::run( { exits => [ 0, 2 ] }, @say, 1 ) }, qr{\ 1:\ err\n}, 'and one that is not still fails' );
    like( dies { App::Clod::Deps::run( { timeout => 1 }, '/bin/sh', '-c', 'sleep 10' ) }, qr{sleep\ 10:\ .*timeout}i, 'and a command that runs longer than the timeout fails' );
    is( App::Clod::Deps::run( { stdin => "a secret\n" }, 'cat' ), "a secret\n", 'with stdin, the command reads that string on its standard input' );
    is( App::Clod::Deps::run( {},                        'cat' ), q{},          'and with none, it reads nothing' );
};

done_testing;
