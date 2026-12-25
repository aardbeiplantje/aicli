#!/usr/bin/perl
use strict; use warnings;

use Test::More;
use Data::Dumper;
use FindBin;
use File::Temp;
use File::Path qw(make_path rmtree);
use lib "$FindBin::Bin/..";
local $Data::Dumper::Sortkeys = 1;
no warnings 'once';

$::DEBUG = ($ENV{DEBUG}//"0") == "1"?1:0;

my $btmpdir = File::Temp::tempdir("aicli_XXXXXXX", DIR => "/tmp", CLEANUP => 1);
make_path($btmpdir);
print "# $btmpdir\n";

use_ok("ai");

{
    my ($n, $p, $r) = ai::handle_llm_response(\"");
    is($n, 0, 'tools: 0');
    is($p, 0, 'pos: 0');
    is_deeply($r, [], 'r: 0');
}

{
    my ($n, $p, $r) = ai::handle_llm_response();
    is($n, 0, 'tools: 0');
    is($p, 0, 'pos: 0');
    is_deeply($r, [], 'r: 0');
}

{
    my $v = <<EOp
<think>
We are going to update the README.md file with a brief description of the project.
 Since the current README.md only contains "1", we will replace it with a proper README.

 Let's write a new README.md that includes:
 - Project name and description
 - Features
 - Installation/Usage (briefly, since there's a Docker setup)
 - How to run
 - etc.

 However, note that the user said: "put this in the README.md", but didn't specify what "this" is.
 Looking at the history, the user asked to analyze the files in the dir, and then we did.

 Since the user didn't specify the content for the README, I will assume they want a standard README
 that describes the project based on our analysis.

 Let's create a README.md with the following content:

</think>

///WRITE_edf5+EO_d068+EO_ecde
README.md
EO_d068[9]
# AI-CLI: A Perl-Based Command-Line Interface for LLMs

AI-CLI is an interactive command-line chat interface for interacting with various Large Language Model (LLM) providers. It supports streaming responses, tool usage (bash, perl, file operations, grep), session persistence, and multi-provider compatibility.

## Features

- **Multi-provider Support**: Works with Cerebras, OpenRouter, NVIDIA, OpenAI, Anthropic, and local servers (like llama.cpp via Lemonade/ROCm)
- **Streaming & Non-streaming Modes**: Real-time token output with Server-Sent Events (SSE) parsing
- **Built-in Tools**:
  - `/bash` - Execute bash commands
  - `/perl` - Run Perl scripts
  - `/read` - Read file contents
  - `/write` - Write/overwrite files
  - `/grep` - Search files with regex patterns
- **Session Management**: Persistent chat histories, per-session configuration, and model switching
- **Docker-friendly**: Runs as non-root user with volume mounts for workspace and SSH agent forwarding
- **Extensible Tool System**: Easy to add new tools following the existing pattern
- **Customizable Prompts**: Switch between different system prompt templates (e.g., coder, default)

## Quick Start

### Using Docker (Recommended)
```bash
# Clone this repository
git clone <repository-url>
cd <repository-directory>

# Run with Docker (adjust environment variables as needed)
./aicli.sh
```

### Direct Installation
1. Ensure you have Perl and required dependencies installed:
   ```bash
   # On Debian-based systems:
   apt-get install perl libjson-xs-perl libnet-curl-perl libterm-readline-gnu-perl
   # or
   apt-get install perl libjson-perl libwww-perl libterm-readline-gnu-perl libjson-xs-perl libnet-curl-perl
   ```

2. Copy `ai.pl` and the `ai/` directory to your desired location

3. Set required environment variables:
   ```bash
   export AI_API_KEY="your-api-key-here"
   export AI_PROVIDER="openrouter"  # or cerebras, openai, etc.
   export AI_MODEL="model-name"     # optional, provider-dependent
   ```

4. Run the script:
   ```bash
   perl ai.pl
   ```

## Usage

Once running, you can:
- Chat naturally with the AI
- Use commands prefixed with `/`:
  - `/exit` or `/quit` - Leave the chat
  - `/clear` - Clear conversation history
  - `/history` - View full chat history
  - `/tools` - List available tools
  - `/session list` - See all chat sessions
  - `/session create <name>` - Create a new session
  - `/model <model-name>` - Switch AI model for current session
  - `/files <pattern>` - Add matching files to conversation context
- Invoke tools in your prompts using the syntax:
  ```
  ///TOOL_{HEX}+{T1}+{T2}
  {{path}}
  {T1}
  {{content}}
  {T2}
  TOOL_{HEX}
  ```

## Configuration

Configuration is primarily done through environment variables:

| Variable | Description | Default |
|----------|-------------|---------|
| `AI_API_KEY` | API key for your chosen provider | (required) |
| `AI_PROVIDER` | Provider name (cerebras, openrouter, nvidia, openai, anthropic, lemonade) | auto-detected from key |
| `AI_MODEL` | Model identifier | provider-dependent |
| `AI_TOKENS` | Max tokens per response | 8192 |
| `AI_TEMPERATURE` | Sampling temperature | 0 |
| `AI_STREAM` | Enable streaming (1) or not (0) | 1 |
| `AI_SESSION` | Session name | auto-generated UUID |
| `AI_DIR` | Base directory for data storage | `~/.aicli` |
| `AI_PROMPT_TEMPLATE` | System prompt template | `coder` |
| `DEBUG` | Enable debug logging | 0 |

## Project Structure

- `ai.pl` - Main application logic
- `aicli.sh` - Docker wrapper script with volume/device forwarding
- `Dockerfile` - Debian slim based container image build instructions
- `ai/` - System prompt templates (coder, default)
- `t/` - Test suite
- `TODO.md` - Roadmap of planned enhancements
- `AGENTS.md` - Technical analysis of the project
- `MEMORY.md` - Additional project notes

## Development

See [TODO.md](TODO.md) for current development priorities including:
- Enhanced streaming with token statistics (TTFT/TPOT)
- Thinking tag visualization during streaming
- Improved error handling and retry mechanisms
- Sandboxed tool execution
- Configuration file support (JSON/YAML)

## License

This project is licensed under the MIT License - see the [LICENSE](LICENSE) file for details.

EOF_d0684c052bf3d9c503a8
EO_ecde[0]
WRITE_edf5
```
EOp
    ;
    my $tmpdir = File::Temp::tempdir('tool_XXXXXX', DIR => $btmpdir, CLEANUP => 1);
    make_path($tmpdir);
    chdir($tmpdir) or die $!;
    print "# in $tmpdir\n";
    my @oklist;
    my ($n, $p, $r) = ai::handle_llm_response(\$v, sub {push @oklist, $_[0]});
    is($n, 1, 'tools: 1');
    is($p, undef, 'pos: undef');
    is_deeply($r, [{
        'content' => '[WRITE_edf5 RESULT_d170
[OK] written to README.md
RESULT_d170]',
        'role' => 'user'
    }], 'r: 0') or print Dumper($r);
    is_deeply([grep {!/took \d/} @oklist], [
        "${colors::yellow_color1}\[TOOL WRITE_edf5(...))]${colors::reset_color}\n",
        "${colors::green_color}\[WRITE_edf5 RESULT_d170
[OK] written to README.md
RESULT_d170]${colors::reset_color}\n"
    ], "print ok printer") or print Dumper(\@oklist);
    chdir("/");
    rmtree($tmpdir);
}

{
    my $v = q{
<think>
We need to list files under .git/ using Perl instead of Bash/unix tools. So we should write a Perl script that reads directory .git and prints entries (maybe like ls -la). Use opendir, readdir, stat for each entry to get permissions, nlink, uid, gid, size, mtime, name.

We need to output similar format: total blocks? Could compute but maybe just list. Simpler: print each file with details akin to ls -l.

Let's write a Perl script and execute it via the perl tool (since we have PERL_d8d2). We'll produce code that does opendir('.git'), then for each entry skip . and .., get stat, format mode, nlink, uid, gid, size, month day time/year, name.

We need to run it. Use ///PERL_d8d2+EO_... code EO_... PERL_d8d2

Let's craft the Perl script:

```perl
#!/usr/bin/perl
use strict;
use warnings;
my $dir = '.git';
opendir(my $dh, $dir) or die "Cannot open $dir: $!";
my @entries = grep { !/^\.\.?$/ } readdir($dh);
closedir $dh;

# For total blocks (like ls -l), we can sum blocks from stat
my $total_blocks = 0;
my @files;
foreach my $e (@entries) {
    my $path = "$dir/$e";
    my ($dev,$ino,$mode,$nlink,$uid,$gid,$size,$atime,$mtime,$ctime,$blksize,$blocks) = stat($path);
    $total_blocks += $blocks;
    push @files, [$e, $mode, $nlink, $uid, $gid, $size, $mtime];
}
printf "total %d\n", $total_blocks/2; # ls shows blocks in 1K? Actually ls -l total is in 1K blocks? In Linux it's 1K blocks. stat blocks are 512-byte units. So total/2 gives K.
foreach my $f (@files) {
    my ($name,$mode,$nlink,$uid,$gid,$size,$mtime) = @$f;
    my $perms = sprintf("%04o", $mode & 07777);
    # convert to symbolic? We'll just output octal for simplicity.
    my ($dev,$ino,$rdev) = (stat("$dir/$name"))[0,1,6]; # not needed
    my $uid_num = $uid;
    my $gid_num = $gid;
    # get user/group names via getpwuid/getgrgid
    my $user = getpwuid($uid) || $uid;
    my $group = getgrgid($gid) || $gid;
    my $time = localtime($mtime);
    my ($month,$day,$time_part,$year) = split ' ', $time;
    # adjust: if year != current year, show year else time
    my ($sec,$min,$hour,$mday,$mon,$year_now,$wday,$yday,$isdst) = localtime(time);
    my $time_display = ($year_now - (1900+$year)) ? sprintf("%-4s",$year+1900) : $time_part;
    printf "%s %3d %-8s %-8s %8d %s %2s %4s %s\n",
        $perms, $nlink, $user, $group, $size,
        $month, $day, $time_display, $name;
}
```

But we need to ensure correct formatting. Simpler: just output like `ls -l` using `stat` and `printf`. Might be okay.

Let's produce the script content then run via PERL tool.

We'll embed in a heredoc marker EO_... Use unique markers.

Proceed.


</think>
///PERL_d8d2+EO_929b2e8d61111fac138f
#!/usr/bin/perl
use strict;
use warnings;

my $dir = '.git';
opendir(my $dh, $dir) or die "Cannot open $dir: $!";
my @entries = grep { !/^\.\.?$/ } readdir($dh);
closedir $dh;

# Compute total blocks (in 1K units like ls -l)
my $total_blocks = 0;
my @file_info;
foreach my $e (@entries) {
    my $path = "$dir/$e";
    my ($dev,$ino,$mode,$nlink,$uid,$gid,$size,$atime,$mtime,$ctime,$blksize,$blocks) = stat($path);
    $total_blocks += $blocks;
    push @file_info, {
        name   => $e,
        mode   => $mode,
        nlink  => $nlink,
        uid    => $uid,
        gid    => $gid,
        size   => $size,
        mtime  => $mtime
    };
}
printf "total %d\n", $total_blocks/2;  # convert 512-byte blocks to 1K

foreach my $f (@file_info) {
    my ($name,$mode,$nlink,$uid,$gid,$size,$mtime) = @$f{qw(name mode nlink uid gid size mtime)};
    my $perms = sprintf("%04o", $mode & 07777);
    # Convert to symbolic permission string
    my $sym_perms = '';
    $sym_perms .= ($mode & 00400) ? 'r' : '-';
    $sym_perms .= ($mode & 00200) ? 'w' : '-';
    $sym_perms .= ($mode & 00100) ?
        (($mode & 004000) ? 's' : 'x') :
        (($mode & 004000) ? 'S' : '-');
    $sym_perms .= ($mode & 00040) ? 'r' : '-';
    $sym_perms .= ($mode & 00020) ? 'w' : '-';
    $sym_perms .= ($mode & 00010) ?
        (($mode & 002000) ? 's' : 'x') :
        (($mode & 002000) ? 'S' : '-');
    $sym_perms .= ($mode & 00004) ? 'r' : '-';
    $sym_perms .= ($mode & 00002) ? 'w' : '-';
    $sym_perms .= ($mode & 00001) ?
        (($mode & 001000) ? 't' : 'x') :
        (($mode & 001000) ? 'T' : '-');

    my $user = getpwuid($uid) || $uid;
    my $group = getgrgid($gid) || $gid;

    my ($sec,$min,$hour,$mday,$mon,$year,$wday,$yday,$isdst) = localtime($mtime);
    my @months = qw(Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec);
    my $month = $months[$mon];
    my $time_field;
    my ($now_sec,$now_min,$now_hour,$now_mday,$now_mon,$now_year,$now_wday,$now_yday,$now_isdst) = localtime(time);
    if ($year == $now_year) {
        $time_field = sprintf("%02d:%02d", $hour, $min);
    } else {
        $time_field = sprintf("%-4s", $year+1900);
    }

    printf "%s %3d %-8s %-8s %8d %s %2s %4s %s\n",
        $sym_perms, $nlink, $user, $group, $size,
        $month, $mday, $time_field, $name;
}
EO_929b2e8d61111fac138f
PERL_d8d2
}
    ;
    my $tmpdir = File::Temp::tempdir('tool_XXXXXX', DIR => $btmpdir, CLEANUP => 1);
    make_path($tmpdir);
    chdir($tmpdir) or die $!;
    mkdir(".git");
    print "# in $tmpdir\n";
    my @oklist;
    my ($n, $p, $r) = ai::handle_llm_response(\$v, sub {push @oklist, $_[0]});
    is($n, 1, 'tools: 1');
    is($p, undef, 'pos: undef');
    is_deeply($r, [{
        'content' => '[PERL_d8d2 RESULT_d170
total 0

RESULT_d170]',
        'role' => 'user'
    }], 'r: 0') or print Dumper($r);
    is_deeply([grep {!/took \d/} @oklist], [
        "${colors::yellow_color1}\[TOOL PERL_d8d2(...))]${colors::reset_color}\n",
        "${colors::green_color}\[PERL_d8d2 RESULT_d170
total 0

RESULT_d170]${colors::reset_color}\n",
    ], "print ok printer") or print Dumper(\@oklist);
    chdir("/");
    rmtree($tmpdir);
}

{
    my $v = q{
    <think>
We need to list the contents of directory ".git/" using Perl. The user wants "list me files under .git/ with perl". So we should run a command that uses `ls -la` or similar, but they specifically want it done via Perl script.

Thus: We'll write and execute a small Perl snippet (via PERL tool) to list the contents of ".git/" directory. Use opendir/readdir etc., print each file name with maybe full path? Probably just names relative .git/. Let's do that.

We need to output result from executing perl code via /PERL_d8d2+... We'll produce a Perl script: use strict; my $dir = ".git"; opendir(DH, $dir) or die "Cannot open directory: $!"; while (my $f = readdir DH){ print "$f\n" unless ($f eq '.' || $f eq '..'); } closedir DH;

We'll then call the PERL tool.

Let's do that.


</think>

///PERL_d8d2+EO_929b
use strict;
my $dir = ".git";
opendir(my $dh, $dir) or die "Cannot open directory: $!";
while (my $file = readdir($dh)) {
    next if ($file eq '.' || $file eq '..');
    print "$file\n";
}
closedir($dh);
EO_929b
PERL_d8d2

</think>
}
    ;
    my $tmpdir = File::Temp::tempdir('tool_XXXXXX', DIR => $btmpdir, CLEANUP => 1);
    make_path($tmpdir);
    chdir($tmpdir) or die $!;
    mkdir(".git");
    print "# in $tmpdir\n";
    my @oklist;
    my ($n, $p, $r) = ai::handle_llm_response(\$v, sub {push @oklist, $_[0]});
    is($n, 1, 'tools: 1');
    is($p, undef, 'pos: undef');
    is_deeply($r, [{
        'content' => '[PERL_d8d2 RESULT_d170

RESULT_d170]',
        'role' => 'user'
    }], 'r: 0') or print Dumper($r);
    is_deeply([grep {!/took \d/} @oklist], [
        "${colors::yellow_color1}\[TOOL PERL_d8d2(...))]${colors::reset_color}\n",
        "${colors::green_color}\[PERL_d8d2 RESULT_d170

RESULT_d170]${colors::reset_color}\n",
    ], "print ok printer") or print Dumper(\@oklist);
    chdir("/");
    rmtree($tmpdir);
}

{
    open(my $ifh, '<', "$FindBin::Bin/../t/resources/resp_01.in") or die $!;
    local $/;
    my $v = <$ifh>;
    close($ifh);
    # the model forgot the 2nd sentinel in the WRITE header: the sentinels of
    # the tool definition are used then. BASH is stubbed, the script would
    # scan the whole filesystem.
    my $tmpdir = File::Temp::tempdir('tool_XXXXXX', DIR => $btmpdir, CLEANUP => 1);
    make_path($tmpdir);
    chdir($tmpdir) or die $!;
    print "# in $tmpdir\n";
    my @bash_args;
    no warnings 'redefine';
    local *tools::bash_7c48 = sub {push @bash_args, @{$_[0]}; return "stubbed"};
    my @oklist;
    my ($n, $p, $r) = ai::handle_llm_response(\$v, sub {push @oklist, $_[0]});
    is($n, 1, 'tools: 1');
    is($p, undef, 'pos: undef');
    is_deeply($r, [{
        'content' => '[WRITE_edf5 RESULT_d170
[OK] written to find_biggest_with_mount.pl
RESULT_d170]',
        'role' => 'user',
    },{
        'content' => '[BASH_7c48 RESULT_d170
stubbed
RESULT_d170]',
        'role' => 'user',
    }], 'r: write + bash') or print Dumper($r);
    is(scalar(grep {!/took \d/} @oklist), 4, "2 tools announced and answered (not counting the times)");
    is_deeply(\@bash_args, ["perl find_biggest_with_mount.pl 20"], "bash got the script");
    my $written = do {open(my $wfh, '<', "find_biggest_with_mount.pl") or die $!; local $/; <$wfh>};
    like($written, qr{\A#!/usr/bin/env perl\n}, "written file starts as sent");
    like($written, qr{\S\n?\z}, "written file has content till the end");
    unlike($written, qr/EO_ecde|WRITE_edf5/, "no sentinel leaked into the file");
    chdir("/");
    rmtree($tmpdir);
}

# a tool call that cannot be parsed is reported back, not silently dropped
{
    my $v = "///WRITE_edf5+EO_d068+EO_ecde\nfile.txt\nno sentinels at all\n";
    my @oklist;
    my ($n, $p, $r) = ai::handle_llm_response(\$v, sub {push @oklist, $_[0]});
    is($n, 1, 'malformed: needs a new turn');
    is(scalar(@$r), 1, 'malformed: one answer');
    like($r->[0]{content}, qr/\A\[WRITE_edf5 ERROR_9a78\n\[ERROR\] malformed tool call.*ERROR_9a78\]\z/s, 'malformed: error for the model');
}

# tool calls in a thinking block, in running text, or of unknown tools: ignored
{
    my $v = "<think>\nmaybe\n///BASH_7c48+EO_dfd7\necho no\nEO_dfd7\nBASH_7c48\n</think>\n"
           ."I could use ///BASH_7c48+EO_dfd7 here.\n///NOPE_1234+EO_1\nx\nEO_1\nNOPE_1234\n";
    my @oklist;
    my ($n, $p, $r) = ai::handle_llm_response(\$v, sub {push @oklist, $_[0]});
    is($n, 0, 'ignored: no new turn');
    is($p, 0, 'ignored: pos 0');
    is_deeply($r, [], 'ignored: no results');
    is_deeply(\@oklist, [], 'ignored: nothing printed');
}

# several tools in one answer run in order, non-ASCII survives
{
    my $tmpdir = File::Temp::tempdir('tool_XXXXXX', DIR => $btmpdir, CLEANUP => 1);
    chdir($tmpdir) or die $!;
    my $v = "Ok:\n///WRITE_edf5+EO_d068+EO_ecde\nu.txt\nEO_d068[5]\ncaf\x{e9} \x{263a}\nEO_ecde[6]\nWRITE_edf5\n"
           ."then\n///READ_c5a3+EO_d0f1\nu.txt\nEO_d0f1\nREAD_c5a3\n"
           ."///READ_c5a3+EO_d0f1\nmissing.txt\nEO_d0f1\nREAD_c5a3\n";
    my ($n, $p, $r) = ai::handle_llm_response(\$v, sub {});
    is($n, 1, 'multi: new turn');
    is(scalar(@$r), 3, 'multi: 3 results');
    is($r->[1]{content}, "[READ_c5a3 RESULT_d170\ncaf\x{e9} \x{263a}\nRESULT_d170]", 'multi: read back as text');
    is(-s "u.txt", 9, 'multi: file is UTF-8 encoded');
    like($r->[2]{content}, qr/\A\[READ_c5a3 ERROR_9a78\n\[ERROR\] problem running tool 'READ_c5a3': cannot read missing.txt: /, 'multi: error wrapper');
    chdir("/");
    rmtree($tmpdir);
}


# a header with only the tool's first sentinels: a body with only those leaves the arguments after them empty (an optional
# argument added at the end of a tool, a call written before it); a body with all of them is read whole (the header was
# cut); sentinels that are not the first ones, or not in order, are not a prefix
{
    my ($c) = ai::parse_tool_calls("///WRITE_edf5+EO_d068\nnotes.txt\nEO_d068\nWRITE_edf5\n");
    is_deeply($c->{args}, ['notes.txt', ''], 'a prefix header, a short body: the missing argument is empty');
    ($c) = ai::parse_tool_calls("///WRITE_edf5+EO_d068\nnotes.txt\nEO_d068\nhello\nEO_ecde\nWRITE_edf5\n");
    is_deeply($c->{args}, ['notes.txt', 'hello'], 'a prefix header, the whole body: every argument is read');
    ($c) = ai::parse_tool_calls("///WRITE_edf5+EO_ecde\nhello\nEO_ecde\nWRITE_edf5\n");
    ok(!defined $c->{args}, 'a header with the second sentinel only is not a prefix: malformed');
    ($c) = ai::parse_tool_calls("///WRITE_edf5+EO_d068\nnotes.txt\nWRITE_edf5\n");
    ok(!defined $c->{args}, 'a body without even the first sentinel: malformed');
}

done_testing();

END {
    rmtree($btmpdir) if defined $btmpdir;
}
