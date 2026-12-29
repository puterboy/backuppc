#============================================================= -*-perl-*-
#
# BackupPC::Xfer::GDrive::Filter package
#
# DESCRIPTION
#
#   Decides which files and folders are included in a backup, using the
#   same rules as rsync.
#
#   $Conf{BackupFilesOnly} and $Conf{BackupFilesExclude} are turned into an
#   ordered rule list exactly as BackupPC::Xfer::Rsync does, and each rule
#   matches as in rsync's exclude.c and wildmatch.c.  The same settings
#   therefore select the same files as they do with $Conf{XferMethod} = "rsync".
#   $Conf{GDriveFilter} adds rules in the syntax of rsync's --filter option.
#
#   Every rule is compiled once into a Perl regular expression, so testing a
#   path costs at most one match per rule.
#
#   This module uses no network and nothing from BackupPC, so it can be
#   tested by itself.  t/filter-rsync.t compares it with the real rsync.
#
# SYNOPSIS
#
#   my($filter, $err) = BackupPC::Xfer::GDrive::Filter->fromConf($conf, $share);
#   die($err) if ( defined($err) );
#   next if ( $filter->excluded("Photos/tmp", 1) );    # 1: it is a folder
#
#   The caller must not descend into an excluded folder: as in rsync, nothing
#   below it can be included again, and excluded() does not check parents.
#
# AUTHOR
#   Jeff Kosowsky
#
# COPYRIGHT
#   Copyright (C) 2026  Jeff Kosowsky
#
#   This program is free software: you can redistribute it and/or modify
#   it under the terms of the GNU General Public License as published by
#   the Free Software Foundation, either version 3 of the License, or
#   (at your option) any later version.
#
#   This program is distributed in the hope that it will be useful,
#   but WITHOUT ANY WARRANTY; without even the implied warranty of
#   MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
#   GNU General Public License for more details.
#
#   You should have received a copy of the GNU General Public License
#   along with this program.  If not, see <http://www.gnu.org/licenses/>.
#
#========================================================================

package BackupPC::Xfer::GDrive::Filter;

use strict;
use warnings;

#
# Merged rule files may merge others.  The limit stops a file that merges itself.
#
use constant MAX_MERGE_DEPTH => 10;

#
# A regular expression that never matches, for patterns that rsync accepts
# but that cannot match anything, such as one with an unclosed "[".
#
use constant NEVER => '(?!)';

#
# The long names of rsync's filter rules, and their one-character forms.
#
my %RULE_CHAR = (
    'clear'     => '!',
    'dir-merge' => ':',
    'exclude'   => '-',
    'hide'      => 'H',
    'include'   => '+',
    'merge'     => '.',
    'protect'   => 'P',
    'risk'      => 'R',
    'show'      => 'S',
);

#
# Rules that select files.  "hide" and "show" act only on the sending side,
# which is the side that matters for a backup.
#
my %SELECT_RULE = (
    '+' => {include => 1},
    'S' => {include => 1},
    '-' => {include => 0},
    'H' => {include => 0},
);

#
# The bytes in each [:name:] class, in the C locale that rsync uses.
#
my %CHAR_CLASS =
  map { $_ => qr/[[:$_:]]/a } qw(alnum alpha blank cntrl digit graph lower print punct space upper xdigit);

###########################################################################
# Public methods
###########################################################################

#
# Create an empty filter, which includes everything.
#
# $rootPath is the path of the share in Drive.  It is needed only for rules
# with the "/" modifier, which match the path from the top of Drive rather
# than from the top of the share.
#
sub new
{
    my($class, $rootPath) = @_;

    $rootPath = _bytes($rootPath // "");
    $rootPath =~ s{^/+|/+$}{}g;
    return bless {
        rules    => [],
        warnings => [],
        rootPath => $rootPath,
    }, $class;
}

#
# Create the filter for one share from the host's settings.
#
# The order is that of BackupPC::Xfer::Rsync, where extra rsync arguments
# come first: GDriveFilter, BackupFilesOnly, BackupFilesExclude.
#
# Returns ($filter, undef), or (undef, $errorMessage) if a rule is invalid.
#
sub fromConf
{
    my($class, $conf, $share, $rootPath) = @_;
    my $filter = $class->new($rootPath);

    my $ok = eval {
        $filter->addFilterRule($_) foreach ( _shareList($conf->{GDriveFilter}, $share) );
        $filter->addOnlyList(_shareList($conf->{BackupFilesOnly}, $share));
        $filter->addPattern($_, 0) foreach ( _shareList($conf->{BackupFilesExclude}, $share) );
        1;
    };
    if ( !$ok ) {
        chomp(my $err = $@);
        return (undef, $err);
    }
    return ($filter, undef);
}

#
# Return true if the path is excluded.
#
# $path is relative to the share, with or without a leading "/".  $isDir is
# true for a folder.
#
sub excluded
{
    my($filter, $path, $isDir) = @_;

    return $filter->check($path, $isDir) < 0;
}

#
# Find the first rule that matches the path.
#
# Returns 1 if that rule includes it, -1 if it excludes it, and 0 if no rule
# matches (which means that it is included).
#
sub check
{
    my($filter, $path, $isDir) = @_;

    $path = _bytes($path);
    $path =~ s{^/}{};
    return 0 if ( $path eq "" );

    foreach my $rule ( @{$filter->{rules}} ) {
        my $match = 0;
        if ( $isDir || !$rule->{dirOnly} ) {
            my $subject = $rule->{before} . $path;
            $subject .= "/" if ( $isDir && $rule->{dirSlash} );
            $match = $subject =~ $rule->{regex};
        }
        next if ( $rule->{negate} ? $match : !$match );
        return $rule->{include} ? 1 : -1;
    }
    return 0;
}

#
# Return messages about settings that are valid but probably not intended.
#
sub configWarnings
{
    my($filter) = @_;

    return @{$filter->{warnings}};
}

#
# Add one pattern, as rsync's --include (if $include is true) or --exclude.
#
# As in rsync, the prefixes "+ " and "- " override $include, and a lone "!"
# removes all earlier rules.
#
sub addPattern
{
    my($filter, $pattern, $include) = @_;

    $pattern = _bytes($pattern // "");
    return if ( $pattern eq "" );
    if ( $pattern eq "!" ) {
        $filter->{rules} = [];
        return;
    }
    if ( $pattern =~ s/^([-+]) // ) {
        $include = $1 eq "+";
        die("Pattern missing after '$1 ' in include/exclude list\n") if ( $pattern eq "" );
    }
    $filter->_addRule($pattern, {include => $include});
    return;
}

#
# Add the rules for a BackupFilesOnly list, as BackupPC::Xfer::Rsync does.
#
# To back up only /home/craig and /var/log, rsync needs every parent folder
# included, and everything else at each level excluded:
#
#     include /home, /home/craig, /var, /var/log
#     exclude /*, /home/*, /var/*
#
sub addOnlyList
{
    my($filter, @only) = @_;
    my(@include, @exclude, %seen);

    foreach my $entry ( @only ) {
        my @parts = grep { $_ ne "" } split(m{/}, _bytes($entry));
        #
        # "/" means everything at this point, so there is nothing to exclude
        #
        my $path = "";
        foreach my $part ( @parts ) {
            push(@exclude, "$path/*") if ( !$seen{"$path/*"}++ );
            $path .= "/$part";
            push(@include, $path) if ( !$seen{"include $path"}++ );
        }
        $seen{"entry $path"} = 1;
    }

    #
    # Listing both /a and /a/b excludes everything else in /a.  rsync does
    # the same, but it surprises people.
    #
    foreach my $path ( @include ) {
        next if ( !$seen{"entry $path"} || !$seen{"$path/*"} );
        push(
            @{$filter->{warnings}},
            "BackupFilesOnly lists both '$path' and something inside it: only the latter will be backed up"
        );
    }

    $filter->_addRule($_, {include => 1}) foreach ( @include );
    $filter->_addRule($_, {include => 0}) foreach ( @exclude );
    return;
}

#
# Add one rule in the syntax of rsync's --filter option, such as "- *.iso",
# "include /Work" or "merge /etc/backuppc/gdrive.rules".
#
# Dies with a message if the rule is invalid or not supported.
#
sub addFilterRule
{
    my($filter, $text, $depth) = @_;

    $text = _bytes($text // "");
    return if ( $text eq "" );

    #
    # A rule is a name, modifiers, one space or "_", and a pattern.  A comma
    # must separate a long name from its modifiers, and may follow a short one.
    #
    my($char, $modifiers, $pattern);
    if ( $text =~ /^([a-z][a-z-]*)(?:,([^ _]*))?(?:[ _](.*))?$/s && $RULE_CHAR{$1} ) {
        ($char, $modifiers, $pattern) = ($RULE_CHAR{$1}, $2, $3);
    } elsif ( $text =~ /^([-+.:!HSPR]),?([^ _]*)(?:[ _](.*))?$/s ) {
        ($char, $modifiers, $pattern) = ($1, $2, $3);
    } else {
        die("Unknown filter rule '$text'\n");
    }
    $modifiers //= "";
    $pattern   //= "";

    if ( $char eq "!" ) {
        die("Unexpected text after '!' in filter rule '$text'\n") if ( "$modifiers$pattern" ne "" );
        $filter->{rules} = [];
        return;
    }
    die("Filter rule '$text' is not supported for Google Drive\n") if ( $char =~ /[:PR]/ );
    die("Pattern missing in filter rule '$text'\n") if ( $pattern eq "" );

    if ( $char eq "." ) {
        die("Modifier not supported in filter rule '$text'\n") if ( $modifiers !~ /^[-+]?$/ );
        $filter->_addRuleFile($pattern, $modifiers, ($depth // 0) + 1);
        return;
    }

    #
    # "s" (sending side) changes nothing in a backup, and "H" and "S" imply it
    #
    die("Modifier not supported in filter rule '$text'\n")
      if ( $modifiers !~ m{^[/!s]*$} || $char =~ /[HS]/ && $modifiers =~ /s/ );
    $filter->_addRule(
        $pattern,
        {
            %{$SELECT_RULE{$char}},
            negate   => scalar($modifiers =~ /!/),
            fullPath => scalar($modifiers =~ m{/}),
        }
    );
    return;
}

###########################################################################
# Private functions
###########################################################################

#
# Return the string as UTF-8 bytes.  rsync compares bytes, so for example "?"
# does not match an accented letter.
#
sub _bytes
{
    my($str) = @_;

    utf8::encode($str) if ( utf8::is_utf8($str) );
    return $str;
}

#
# Return the entries of an include/exclude setting that apply to a share.
# The setting can be a string, a list, or a hash of either by share name,
# in which "*" applies to the shares that are not listed.
#
sub _shareList
{
    my($value, $share) = @_;

    $value = exists($value->{$share}) ? $value->{$share} : $value->{'*'} if ( ref($value) eq "HASH" );
    return if ( !defined($value) );
    return ref($value) eq "ARRAY" ? @$value : ($value);
}

#
# Add the rules in a file on the BackupPC server.  Blank lines and lines
# starting with "#" or ";" are ignored.
#
# $only is "-" or "+" if every line is just a pattern to exclude or include,
# or "" if every line is a complete rule.
#
sub _addRuleFile
{
    my($filter, $file, $only, $depth) = @_;

    die("Filter file name '$file' must start with '/'\n")  if ( $file !~ m{^/} );
    die("Filter files are nested too deeply at '$file'\n") if ( $depth > MAX_MERGE_DEPTH );
    open(my $fh, "<:raw", $file) || die("Can't open filter file '$file': $!\n");
    my $content = do { local($/); <$fh> };
    close($fh) || die("Can't read filter file '$file': $!\n");

    foreach my $line ( split(/[\r\n]+/, $content // "") ) {
        next if ( $line =~ /^(?:[#;]|$)/ );
        if ( $only ne "" ) {
            $filter->_addRule($line, {include => $only eq "+"});
        } else {
            $filter->addFilterRule($line, $depth);
        }
    }
    return;
}

#
# Compile a pattern and append it to the rule list.
#
# $rule holds the settings already known: include, negate (true if the rule
# applies to everything that does not match) and fullPath (true to match the
# path from the top of Drive).  This function adds:
#
#   regex     the compiled pattern
#   before    text put in front of the path before matching
#   dirOnly   true if the rule applies only to folders
#   dirSlash  true if a folder's path gets a "/" at the end before matching
#
# How much of the path is compared depends on the pattern, as in rsync's
# rule_matches():
#
#   - Starts with "/" or "**": the whole path.
#   - Contains "**" elsewhere: from the top, or from after any "/".
#   - Contains "/": as many trailing parts of the path as the pattern has.
#   - Otherwise: the last part of the path, which is the name.
#
# The last three all become "at the top, or after any /".  Without "**", a
# pattern matches exactly as many "/" as it contains, so the number of parts
# is right by itself.
#
sub _addRule
{
    my($filter, $pattern, $rule) = @_;

    $rule->{dirOnly}  = length($pattern) > 1 && $pattern =~ s{/$}{};
    $rule->{dirSlash} = $pattern =~ /\*\*\*$/;                         # "x/***" also matches the folder x
    $rule->{before}   = "";

    my $slashCnt  = $pattern =~ tr{/}{};
    my $starStar  = $pattern =~ /\*\*/;
    my $wholePath = $pattern =~ m{^(?:/|\*\*)};

    if ( $rule->{fullPath} && $filter->{rootPath} ne "" && ($slashCnt || $starStar) ) {
        $rule->{before} = "$filter->{rootPath}/";
    } elsif ( $pattern =~ /^\*\*/ ) {
        $rule->{before} = "/";                                         # lets "**/tmp" match a tmp at the top
    }

    my($regex, $slashMatchCnt) = _globToRegex($pattern =~ s{^/}{}r);
    if ( $wholePath ) {
        $rule->{regex} = qr/\A$regex\z/s;
    } elsif ( !$starStar && $slashMatchCnt != $slashCnt ) {
        #
        # rsync counts a "/" inside [...] as a part of the pattern, although
        # it never matches, so the number of parts is never right
        #
        $rule->{regex} = NEVER;
    } else {
        $rule->{regex} = qr{\A(?:.*/)?$regex\z}s;
    }
    push(@{$filter->{rules}}, $rule);
    return;
}

#
# Translate an rsync pattern into a regular expression.
#
# Returns the expression, and how many "/" it matches outside of "**".
#
sub _globToRegex
{
    my($pattern) = @_;

    #
    # rsync treats a pattern as plain text, including any "\", unless it has a wildcard
    #
    return (quotemeta($pattern), $pattern =~ tr{/}{}) if ( $pattern !~ /[*?\[]/ );

    my($regex, $slashCnt) = ("", 0);
    pos($pattern) = 0;
    while ( pos($pattern) < length($pattern) ) {
        if ( $pattern =~ /\G\*\*+/gc ) {
            $regex .= ".*";
        } elsif ( $pattern =~ /\G\*/gc ) {
            $regex .= "[^/]*";
        } elsif ( $pattern =~ /\G\?/gc ) {
            $regex .= "[^/]";
        } elsif ( $pattern =~ /\G\[/gc ) {
            my $set = _charSetToRegex(\$pattern);
            return (NEVER, $slashCnt) if ( !defined($set) );
            $regex .= $set;
        } elsif ( $pattern =~ /\G(?:\\(.)|([^\\]))/gcs ) {
            my $literal = $1 // $2;
            $slashCnt++ if ( $literal eq "/" );
            $regex .= quotemeta($literal);
        } else {
            return (NEVER, $slashCnt);    # nothing follows the final "\"
        }
    }
    return ($regex, $slashCnt);
}

#
# Translate a [...] set, starting just after the "[".
#
# $patternRef refers to the pattern, whose pos() is moved to after the "]".
# Returns undef if the set is not closed or names an unknown class.
#
# The result lists the matching bytes, so that no character in the set can
# have a special meaning in Perl.  "/" never matches, even in [^...].
#
sub _charSetToRegex
{
    my($patternRef) = @_;
    my $negate = $$patternRef =~ /\G[!^]/gc;
    my($prev, %set);

    #
    # A "]" is literal if it comes first
    #
    for ( my $first = 1 ; $first || $$patternRef !~ /\G\]/gc ; $first = 0 ) {
        if ( defined($prev) && $$patternRef =~ /\G-(?!\])(?:\\(.)|([^\\]))/gcs ) {
            $set{$_} = 1 foreach ( ord($prev) .. ord($1 // $2) );
            $prev = undef;    # the end of a range cannot start another
        } elsif ( $$patternRef =~ /\G\[:([^\]]*):\]/gc ) {
            my $class = $CHAR_CLASS{$1} // return;
            $set{$_} = 1 foreach ( grep { chr($_) =~ $class } 0 .. 255 );
            $prev = undef;
        } elsif ( $$patternRef =~ /\G(?:\\(.)|([^\\]))/gcs ) {
            $prev = $1 // $2;
            $set{ord($prev)} = 1;
        } else {
            return;           # the pattern ended inside the set
        }
    }

    my @bytes = grep { ($negate xor $set{$_}) && $_ != ord("/") } 0 .. 255;
    return NEVER if ( !@bytes );
    return "[" . join("", map { sprintf("\\x%02x", $_) } @bytes) . "]";
}

1;
