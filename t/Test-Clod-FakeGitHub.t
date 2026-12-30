#!perl
use 5.040;
no autovivification;
use warnings FATAL => 'all';
use re '/aasx';
use Test2::V0;
use Test2::Plugin::NoWarnings;
use FindBin::libs;
use File::Temp ();
use Test::Mojo ();

use Test::Clod::FakeGitHub ();

my $tmp    = File::Temp->newdir;
my $remote = "$tmp/remote";

subtest 'a pull request that the fake opens' => sub {
    Test::Clod::FakeGitHub::seed( "$remote", 'Test-Org/one', 'README', "one\n" );
    my $bare = "$remote/Test-Org/one.git";
    Test::Clod::FakeGitHub::git( q{-C}, $bare, qw{branch the-branch main} );
    my $sha = Test::Clod::FakeGitHub::git( q{-C}, $bare, qw{rev-parse main} );
    chomp $sha;

    my ( %state, @calls );
    my $t = Test::Mojo->new( Test::Clod::FakeGitHub::app( state => \%state, calls => \@calls, remote => "$remote" ) );
    $t->post_ok( '/repos/Test-Org/one/pulls', json => { title => 'A title', body => 'A body', head => 'the-branch', base => 'main' } )->status_is(201)->json_is( '/number', 101 );
    $t->get_ok('/repos/Test-Org/one/pulls/101')->status_is(200);
    $t->json_is( '/head/repo/full_name', 'Test-Org/one', 'it answers for it, from a branch of the same repository, so it is no fork' );
    $t->json_is( '/head/ref', 'the-branch' )->json_is( '/head/sha', $sha, 'at the commit of the branch' );
    $t->json_is( '/base/ref', 'main' )->json_is( '/body', 'A body' );
    $t->get_ok('/repos/Test-Org/two/pulls/101')->json_is( '/body', 'old body', 'a pull request of another repository is not that one' );

    $state{pull} = { body => 'named', head => { sha => 'def' } };
    $t->get_ok('/repos/Test-Org/one/pulls/101')->json_is( '/body', 'named', 'and a pull that the state names wins' );
};

done_testing;
