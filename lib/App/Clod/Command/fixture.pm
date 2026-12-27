package App::Clod::Command::fixture;    ## no critic (NamingConventions::Capitalization) -- Mojolicious runs this package as the command clod fixture

# ABSTRACT: Write a fixture of a job, for clod-replica run

use 5.040;
no autovivification;
use warnings FATAL => 'all';
use re '/aasx';
use Mojo::Base 'Mojolicious::Command', -signatures;

use Fcntl qw{O_WRONLY O_CREAT O_EXCL};

use App::Clod::Replica ();

has description => 'Write a fixture of a job, for clod-replica run';
has usage       => <<'EOF_USAGE';
Usage: clod fixture JOB DIR

  Makes the directory DIR, and writes into it a fixture of the job: the
  job, the keys of clod.conf that decide what it does, and the transcripts
  of its last attempt.  clod-replica run DIR runs the job again in the
  replica.  Only the account that runs this can read DIR, because a
  transcript holds what a tool printed.
EOF_USAGE

=method run

C<($job, $dir)>.  Makes the directory C<$dir>, mode 0700, and writes each
file of L<App::Clod::Replica/fixture> of the job C<$job> into it, mode 0600.
Prints C<$dir>.  Dies with the usage when C<$job> is not a job id or there
is no C<$dir>, when C<$dir> cannot be made, as when it is there already,
and as L<App::Clod::Replica/fixture> dies.

    $command->run( 86313, '/path/to/fixture' );

=cut

sub run ( $self, $job = q{}, $dir = q{} ) {
    die $self->usage if $job !~ m{\A\d+\z} || $dir eq q{};
    my $files = App::Clod::Replica::fixture( $self->app->minion, $self->app->clod_config, $job );
    mkdir $dir, oct '0700' or die "$dir: $!\n";
    for my $name ( sort keys %$files ) {
        my $file = "$dir/$name";
        sysopen my $fh, $file, O_WRONLY | O_CREAT | O_EXCL, oct '0600' or die "$file: $!\n";
        print {$fh} $files->{$name} or die "$file: $!\n";
        close $fh                   or die "$file: $!\n";
    }
    say {*STDOUT} $dir or die "Cannot print: $!\n";
    return;
}

1;

=head1 SYNOPSIS

    clod fixture 86313 /path/to/fixture
    clod-replica run /path/to/fixture

=head1 DESCRIPTION

The side of L<App::Clod::Replica/fixture> on the host of the bot.  Run it
as the account of the worker, because nobody else can read the evidence.
The fixture names its repositories by URL, so it holds no clone, and
L<App::Clod::Replica/run> clones them.

=cut
