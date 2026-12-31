package SSE;
# The events of a server-sent stream, as a test reads them. A keep-alive comment (": ping", every 15 s
# from the web interface) may come in front of an event, or between two events, in the same read as they
# are: each is taken off the buffer in the order it came, so a comment never hides the events behind it.
use strict; use warnings;

# take the complete events off the start of the buffer ($buf is a reference); returns [type, data] for each
sub take {
    my ($buf) = @_;
    my @events;
    while (1) {
        if ($$buf =~ s/\A(?::[^\n]*|retry: \d+)\n\n//s) { next }
        $$buf =~ s/\Aid: [^\n]+\n(?=event: )//;   # the ID of an event (the page sends it back when it comes again)
        if ($$buf =~ s/\A(event: (\w+)\ndata: (.*?)\n\n)//s) { push @events, [$2, $3]; next }
        last;
    }
    return @events;
}

1;
