#!/usr/bin/env perl
use 5.040;
use warnings FATAL => 'all';
use re '/aasx';
no autovivification;

use IO::Uncompress::Gunzip ();
use List::Util             ();
use Mojo::JSON             ();
use Mojo::URL              ();

=head1 NAME

chrome-trace.pl - what a performance trace of Chrome says about a page load

=head1 SYNOPSIS

    perl .claude/skills/inspecting-clod/scripts/chrome-trace.pl ~/clod-trace

=head1 DESCRIPTION

Reads a trace that the Performance panel of Chrome saved, compressed with C<gzip>
or not, and prints, in milliseconds from the start of the navigation:

=over 4

=item * the paint and load marks, with the element of each candidate for the largest paint, C<largestContentfulPaint>,

=item * each request: start, end, duration, wait for the first byte, status, bytes, and whether it blocked the render,

=item * the main-thread tasks longer than 50 ms, and the time of the main kinds of work.

=back

A request with no end did not finish before the trace stopped.  That is
usually the slow one.  A request to the host of the page shows only its path,
so the output can go into an issue.

=cut

my $file = shift // die "usage: $0 TRACE\n";
my $z    = IO::Uncompress::Gunzip->new( $file, Transparent => 1 ) or die "$file: $IO::Uncompress::Gunzip::GunzipError\n";
my $raw  = do { local $/ = undef; $z->getline };
my $data = Mojo::JSON::decode_json($raw);
my @ev   = @{ ref $data eq 'HASH' ? $data->{traceEvents} : $data };

my @navs  = map { $_->{ts} } grep { ( $_->{name} // q{} ) eq 'navigationStart' } @ev;
my $start = List::Util::min( @navs ? @navs : map { $_->{ts} || () } @ev );
my sub ms ($ts) { return ( $ts - $start ) / 1000 }

# The data of an event, or an empty hash when it has none.
my sub data_of ($e) {
    my $args = $e->{args} // {};
    return ref $args->{data} eq 'HASH' ? $args->{data} : {};
}

my %page_host;
for my $name (qw{navigationStart firstContentfulPaint largestContentfulPaint::Candidate domContentLoadedEventEnd loadEventEnd}) {
    for my $e ( grep { ( $_->{name} // q{} ) eq $name } @ev ) {
        my $d    = data_of($e);
        my $what = join q{ }, map { "$_=$d->{$_}" } grep { defined $d->{$_} } qw{nodeName type size};
        $page_host{ Mojo::URL->new( $d->{documentLoaderURL} )->host // q{} } = 1 if $d->{documentLoaderURL};
        printf "%-36s %8.0f ms  %s\n", $name, ms( $e->{ts} ), $what;
    }
}

my ( %req, @order );
for my $e (@ev) {
    my $name = $e->{name} // next;
    my $d    = data_of($e);
    my $id   = $d->{requestId} // next;
    if ( $name eq 'ResourceSendRequest' ) {
        push @order, $id;
        $req{$id} = { url => $d->{url}, start => ms( $e->{ts} ), blocking => $d->{renderBlocking} };
        $page_host{ Mojo::URL->new( $d->{url} )->host // q{} } = 1 if ( $d->{resourceType} // q{} ) eq 'Document';
    }
    next if !$req{$id};
    if ( $name eq 'ResourceReceiveResponse' ) {
        my $t = $d->{timing} // {};
        $req{$id}{status} = $d->{statusCode};
        $req{$id}{ttfb}   = ( $t->{receiveHeadersStart} // $t->{receiveHeadersEnd} // 0 ) - ( $t->{sendEnd} // 0 ) if %$t;
    }
    elsif ( $name eq 'ResourceFinish' ) {
        $req{$id}{end}   = $d->{finishTime} ? ms( $d->{finishTime} * 1e6 ) : ms( $e->{ts} );
        $req{$id}{bytes} = $d->{encodedDataLength};
    }
}

my @lines = ("\n   start      end      dur     ttfb status    bytes blocking         url\n");
for my $r ( sort { $a->{start} <=> $b->{start} } map { $req{$_} } List::Util::uniq @order ) {
    my $end  = defined $r->{end} ? sprintf( '%8.0f %8.0f', $r->{end}, $r->{end} - $r->{start} ) : sprintf( '%17s', 'did not finish' );
    my $url  = Mojo::URL->new( $r->{url} // q{} );
    my $show = $page_host{ $url->host    // q{} } ? $url->path_query : $r->{url} // q{};
    push @lines, sprintf "%8.0f %s %8.0f %6s %8s %-16s %s\n", $r->{start}, $end, $r->{ttfb} // 0, $r->{status} // q{-}, $r->{bytes} // q{-}, $r->{blocking} // q{-}, $show;
}

my @long = reverse sort { $a->{dur} <=> $b->{dur} } grep { ( $_->{name} // q{} ) =~ m{\A(?:ThreadControllerImpl::)?RunTask\z} && ( $_->{dur} // 0 ) > 50_000 } @ev;
push @lines, sprintf "\nmain-thread tasks over 50 ms: %d, %.0f ms in all\n", scalar @long, List::Util::sum0( map { $_->{dur} } @long ) / 1000;
for my $task ( @long[ 0 .. List::Util::min( 9, $#long ) ] ) {
    push @lines, sprintf "  at %8.0f ms for %6.0f ms\n", ms( $task->{ts} ), $task->{dur} / 1000;
}

my %kinds = map { $_ => 0 } qw{ParseHTML EvaluateScript v8.compile FunctionCall Layout UpdateLayoutTree Paint ParseAuthorStyleSheet TimerFire};
for my $e ( grep { ( $_->{ph} // q{} ) eq 'X' && exists $kinds{ $_->{name} // q{} } } @ev ) {
    $kinds{ $e->{name} } += ( $e->{dur} // 0 ) / 1000;
}
push @lines, "\ntime by kind of work:\n";
for my $kind ( reverse sort { $kinds{$a} <=> $kinds{$b} } grep { $kinds{$_} } keys %kinds ) {
    push @lines, sprintf "  %-22s %8.0f ms\n", $kind, $kinds{$kind};
}
print @lines;
