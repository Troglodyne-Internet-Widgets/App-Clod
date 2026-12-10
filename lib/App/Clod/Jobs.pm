package App::Clod::Jobs;

# ABSTRACT: Lists and counts the jobs of Minion without the children of each

use 5.040;
no autovivification;
use warnings FATAL => 'all';
use re '/aasx';

=head1 SYNOPSIS

    my $jobs = App::Clod::Jobs::list( $minion, { tasks => ['harness_fix'], states => ['finished'] } );
    for my $info (@$jobs) { say "$info->{id} $info->{result}{pr_url}" }
    say App::Clod::Jobs::count( $minion, { states => ['failed'] } ), ' failed';

=head1 DESCRIPTION

L<Minion/jobs> gives each job its C<children>, and the SQLite backend works
them out, for each job of a page, from the C<parents> of every job.  That
costs far more than the rest of the page, and its C<total> fetches a page
too.  The pages of the bot read many lists of jobs, and none of them reads
C<children>.  So this module runs the same select without them, and a count
on its own.  It is for the SQLite backend, which is the only one that
L<App::Clod> sets up.

=cut

# The where clause and its values for the options of list and count.
my sub where_of ($options) {
    my ( @where, @bind );
    for my $column (qw{task state}) {
        my $values = $options->{"${column}s"} // next;
        push @where, @$values ? "$column in (" . join( q{,}, ('?') x @$values ) . ')' : 'false';
        push @bind,  @$values;
    }
    if ( defined( my $after = $options->{finished_after} ) ) {
        push @where, q{finished >= datetime(?, 'unixepoch')};
        push @bind,  $after;
    }
    push @where, q{(state != 'inactive' or expires is null or expires > datetime('now'))};
    return ( join( ' and ', @where ), @bind );
}

=func list

C<($minion, \%options)>.  The jobs that match all the options, the newest
first, as L<Minion/jobs> orders them.  Each option is optional:

=over 4

=item C<tasks>, C<states>

Array references: a job of one of these tasks, in one of these states.

=item C<finished_after>

An epoch: a job that finished at or after it.

=item C<limit>

The most jobs to return.  Without it, every job that matches.

=back

An inactive job whose C<expires> is past is not listed, as L<Minion/jobs>
leaves it out.

Returns ArrayRef[HashRef]: each job as L<Minion/jobs> gives it, with C<id>,
C<task>, C<state>, C<queue>, C<priority>, C<attempts>, C<retries>,
C<worker>, C<lax>, the decoded C<args>, C<notes>, C<parents> and C<result>,
and the times C<created>, C<delayed>, C<expires>, C<started>, C<retried> and
C<finished>, in epoch seconds.  It has no C<children>.

    my $failed = App::Clod::Jobs::list( $minion, { states => ['failed'], limit => 20 } );

=cut

sub list ( $minion, $options = {} ) {
    my ( $where, @bind ) = where_of($options);
    my $limit = defined $options->{limit} ? 'limit ' . ( 0 + $options->{limit} ) : q{};
    my $sql   = sprintf <<~'SQL', $where, $limit;
        select id, args, attempts, lax, notes, parents, priority, queue, result, retries, state, task, worker,
          strftime('%%s', created) as created, strftime('%%s', delayed) as delayed,
          strftime('%%s', expires) as expires, strftime('%%s', finished) as finished,
          strftime('%%s', retried) as retried, strftime('%%s', started) as started
        from minion_jobs where %s order by id desc %s
        SQL
    return $minion->backend->sqlite->db->query( $sql, @bind )->expand( json => [qw{args notes parents result}] )->hashes->to_array;
}

=func count

C<($minion, \%options)>.  How many jobs L</list> lists with the same
C<tasks>, C<states> and C<finished_after>.

Returns Int.

    my $waiting = App::Clod::Jobs::count( $minion, { tasks => ['self_check'], states => ['inactive'] } );

=cut

sub count ( $minion, $options = {} ) {
    my ( $where, @bind ) = where_of($options);
    my $sql = sprintf 'select count(*) from minion_jobs where %s', $where;
    return 0 + $minion->backend->sqlite->db->query( $sql, @bind )->arrays->first->[0];
}

1;
