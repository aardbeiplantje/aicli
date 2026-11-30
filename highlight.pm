package highlight;
# Syntax highlighting of code: the terminal (md.pm for code blocks, the diffs of ai.pm) and the
# page (its diffs come from here, its code blocks from ai/ui/highlight.js). The rules of the two
# are the same, and t/160_highlight.t checks that they give the same tokens.
#
# tokens($lang, $text) gives [class, text] pairs whose texts join back to $text, for a whole text
# (a comment or a string may run over lines). lines() splits them at the newlines. Classes: com
# (comment), str (string), num (number), kw (keyword), var (variable); '' is plain text.
# language($name) takes a language name, a file's name or a code fence's tag.
#
# Only what the rules below name is coloured: no parser, no state beyond the text itself.

use strict; use warnings;

my %ALIAS = (
    c => 'c', h => 'c', cc => 'c', cpp => 'c', cxx => 'c', hpp => 'c', hh => 'c', hxx => 'c', 'c++' => 'c', cplusplus => 'c',
    go => 'go',
    rs => 'rust', rust => 'rust',
    js => 'javascript', mjs => 'javascript', cjs => 'javascript', jsx => 'javascript', ts => 'javascript',
    tsx => 'javascript', javascript => 'javascript', typescript => 'javascript',
    pl => 'perl', pm => 'perl', t => 'perl', perl => 'perl',
    py => 'python', python => 'python', py3 => 'python',
    sh => 'shell', bash => 'shell', zsh => 'shell', shell => 'shell',
    json => 'json',
);

my %WORDS = (
    c => 'auto break case char const continue default do double else enum extern float for goto if inline int long
        register restrict return short signed sizeof static struct switch typedef union unsigned void volatile while
        bool class namespace public private protected template typename using new delete nullptr true false NULL
        virtual override constexpr try catch throw operator this const_cast static_cast dynamic_cast reinterpret_cast',
    go => 'break case chan const continue default defer else fallthrough for func go goto if import interface map
        package range return select struct switch type var nil true false iota',
    rust => 'as break const continue crate else enum extern false fn for if impl in let loop match mod move mut pub
        ref return self Self static struct super trait true type unsafe use where while async await dyn',
    javascript => 'break case catch class const continue debugger default delete do else export extends finally for
        function if import in instanceof let new return super switch this throw try typeof var void while with yield
        async await of true false null undefined interface type enum implements readonly',
    perl => 'my our local sub package use no require if elsif else unless while until for foreach return print printf
        sprintf die eval do last next redo and or not defined undef ref bless wantarray __PACKAGE__ qw',
    python => 'and as assert async await break class continue def del elif else except finally for from global if
        import in is lambda nonlocal not or pass raise return try while with yield None True False self',
    shell => 'if then else elif fi case esac for while until do done in function select return local export readonly
        unset shift exit break continue',
    json => 'true false null',
);

my %SPEC = (
    c          => {line => ['//'], block => ['/*', '*/'], quotes => ['"', "'"]},
    go         => {line => ['//'], block => ['/*', '*/'], quotes => ['"', "'", '`'], multi => '`'},
    rust       => {line => ['//'], block => ['/*', '*/'], quotes => ['"', "'"]},
    javascript => {line => ['//'], block => ['/*', '*/'], quotes => ['"', "'", '`'], multi => '`'},
    perl       => {line => ['#'], quotes => ['"', "'"], var => qr/[\$\@%]#?[A-Za-z_][A-Za-z0-9_]*/},
    python     => {line => ['#'], quotes => ['"', "'"], triple => 1},
    shell      => {line => ['#'], quotes => ['"', "'"], var => qr/\$[A-Za-z_][A-Za-z0-9_]*/},
    json       => {quotes => ['"']},
);
$SPEC{$_}{kw} = {map {$_ => 1} split ' ', $WORDS{$_}} for keys %WORDS;

my %ANSI = (
    com => "\033[38;5;244m", # comments: grey
    str => "\033[38;5;113m", # strings: green
    num => "\033[38;5;173m", # numbers: orange
    kw  => "\033[38;5;75m",  # keywords: blue
    var => "\033[38;5;80m",  # variables: teal
);

# the language of a name: 'perl', 'Foo.pm' (its extension), a fence's tag ('perl' from "```perl")
sub language {
    my ($name) = @_;
    return undef unless defined $name;
    my $x = lc $name;
    $x =~ s/\s.*\z//s;                      # a fence's tag: its first word
    $x = $1 if $x =~ m{\.([a-z0-9+]+)\z};    # a file name: its extension
    return $ALIAS{$x};
}

sub tokens {
    my ($lang, $text) = @_;
    $text //= '';
    my $spec = defined $lang ? $SPEC{$lang} : undef;
    return length($text) ? [['', $text]] : [] unless $spec;
    my @out;
    my $add = sub {
        my ($cls, $t) = @_;
        return unless length $t;
        if(@out and $out[-1][0] eq $cls){ $out[-1][1] .= $t } else { push @out, [$cls, $t] }
    };
    my $len = length $text;
    my $p = 0;
    TOKEN: while($p < $len){
        if($spec->{block}){
            my ($open, $close) = @{$spec->{block}};
            if(substr($text, $p, length $open) eq $open){
                my $end = index($text, $close, $p + length $open);
                $end = $end < 0 ? $len : $end + length $close;
                $add->(com => substr($text, $p, $end - $p));
                $p = $end;
                next TOKEN;
            }
        }
        foreach my $mark (@{$spec->{line} || []}){
            if(substr($text, $p, length $mark) eq $mark){
                my $end = index($text, "\n", $p);
                $end = $len if $end < 0;
                $add->(com => substr($text, $p, $end - $p));
                $p = $end;
                next TOKEN;
            }
        }
        my $c = substr($text, $p, 1);
        if(grep {$_ eq $c} @{$spec->{quotes} || []}){
            my $stop;
            if($spec->{triple} and substr($text, $p, 3) eq ($c x 3)){
                my $close = index($text, $c x 3, $p + 3);
                $stop = $close < 0 ? $len : $close + 3;
            } else {
                my $multi = (defined $spec->{multi} and $spec->{multi} eq $c);
                my $i = $p + 1;
                while($i < $len){
                    my $d = substr($text, $i, 1);
                    if($d eq '\\'){ $i += 2; next }
                    if($d eq $c){ $i++; last }
                    last if $d eq "\n" and !$multi;
                    $i++;
                }
                $stop = $i > $len ? $len : $i;
            }
            $add->(str => substr($text, $p, $stop - $p));
            $p = $stop;
            next TOKEN;
        }
        if($spec->{var}){
            pos($text) = $p;
            if($text =~ m/\G$spec->{var}/gc){
                $add->(var => substr($text, $p, pos($text) - $p));
                $p = pos($text);
                next TOKEN;
            }
        }
        pos($text) = $p;
        if($text =~ m/\G([A-Za-z_][A-Za-z0-9_]*)/gc){
            my $word = $1;
            $add->($spec->{kw}{$word} ? 'kw' : '', $word);
            $p = pos($text);
            next TOKEN;
        }
        if($text =~ m/\G(0[xX][0-9a-fA-F_]+|[0-9][0-9_]*(?:\.[0-9]+)?(?:[eE][-+]?[0-9]+)?)/gc){
            $add->(num => $1);
            $p = pos($text);
            next TOKEN;
        }
        $add->('', $c);
        $p++;
    }
    return \@out;
}

# the tokens split at the newlines: one list of [class, text] for each line of the text
sub lines {
    my ($tokens) = @_;
    my @lines = ([]);
    foreach my $t (@{$tokens // []}){
        my ($cls, $txt) = @$t;
        my @parts = split /\n/, $txt, -1;
        for my $k (0 .. $#parts){
            push @lines, [] if $k > 0;
            push @{$lines[-1]}, [$cls, $parts[$k]] if length $parts[$k];
        }
    }
    return \@lines;
}

# the escape that starts a class of token in the terminal ('' for plain text; end it with a reset)
sub ansi {
    my ($cls) = @_;
    return $ANSI{$cls // ''} // '';
}

1;
