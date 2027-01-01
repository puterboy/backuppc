#============================================================= -*-perl-*-
#
# BackupPC::Xfer::GDrive::Formats package
#
# DESCRIPTION
#
#   Decides how each Google Drive item is stored, from its MIME type.
#
#   Ordinary files are stored as they are.  Google's own documents have no
#   content that can be downloaded, so they are exported in a format chosen
#   with $Conf{GDriveExportFormat}.  Items that cannot be exported, such as
#   Maps, become a small file with their web address.
#
#   This module uses no network and nothing from BackupPC, so it can be
#   tested by itself.
#
# SYNOPSIS
#
#   my $formats = BackupPC::Xfer::GDrive::Formats->new($conf);
#   my $how = $formats->storage("application/vnd.google-apps.document");
#   # {kind => "export", ext => "docx", mimeType => "application/vnd...", restorable => 1}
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

package BackupPC::Xfer::GDrive::Formats;

use strict;
use warnings;

use constant GOOGLE_TYPE   => "application/vnd.google-apps.";
use constant FOLDER_TYPE   => GOOGLE_TYPE . "folder";
use constant SHORTCUT_TYPE => GOOGLE_TYPE . "shortcut";

#
# MIME types of the export formats, by extension.  "zip" is a web page with its
# pictures.
#
my %MIME = (
    csv  => "text/csv",
    docx => "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
    epub => "application/epub+zip",
    html => "text/html",
    jpg  => "image/jpeg",
    json => "application/vnd.google-apps.script+json",
    md   => "text/markdown",
    mp4  => "video/mp4",
    odp  => "application/vnd.oasis.opendocument.presentation",
    ods  => "application/vnd.oasis.opendocument.spreadsheet",
    odt  => "application/vnd.oasis.opendocument.text",
    pdf  => "application/pdf",
    png  => "image/png",
    pptx => "application/vnd.openxmlformats-officedocument.presentationml.presentation",
    rtf  => "application/rtf",
    svg  => "image/svg+xml",
    tsv  => "text/tab-separated-values",
    txt  => "text/plain",
    xlsx => "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
    zip  => "application/zip",
);

#
# The kinds of Google documents that can be exported.  For each one:
#
#   type        the end of its MIME type
#   restorable  formats that Google can convert back into such a document
#   other       formats that it cannot
#   presets     what "office", "opendocument" and "pdf" mean for it
#
my %DOCUMENT = (
    docs => {
        type       => "document",
        restorable => [qw(docx odt rtf html txt md)],
        other      => [qw(pdf epub zip)],
        presets    => {office => "docx", opendocument => "odt", pdf => "pdf"},
    },
    sheets => {
        type       => "spreadsheet",
        restorable => [qw(xlsx ods csv tsv)],
        other      => [qw(pdf zip)],
        presets    => {office => "xlsx", opendocument => "ods", pdf => "pdf"},
    },
    slides => {
        type       => "presentation",
        restorable => [qw(pptx odp)],
        other      => [qw(pdf txt)],
        presets    => {office => "pptx", opendocument => "odp", pdf => "pdf"},
    },
    drawings => {
        type       => "drawing",
        restorable => [],
        other      => [qw(svg pdf png jpg)],
        presets    => {office => "svg", opendocument => "svg", pdf => "pdf"},
    },
    scripts => {
        type       => "script",
        restorable => [qw(json)],
        other      => [],
        presets    => {office => "json", opendocument => "json", pdf => "json"},
    },
    vids => {
        type       => "vid",
        restorable => [],
        other      => [qw(mp4)],
        presets    => {office => "mp4", opendocument => "mp4", pdf => "mp4"},
    },
);

my @PRESETS = qw(office opendocument pdf);

#
# Create the object from $Conf{GDriveExportFormat}: one preset for
# everything, or a hash of exceptions in which "*" is the default.
#
# Dies with a message if the setting is invalid.
#
sub new
{
    my($class, $conf) = @_;
    my $setting = $conf->{GDriveExportFormat} // "office";
    my %chosen  = ref($setting) eq "HASH" ? %$setting : ("*" => $setting);
    my $default = delete($chosen{"*"}) // "office";

    die("\$Conf{GDriveExportFormat} must be " . _list(@PRESETS, "off") . " for '*', not '$default'\n")
      if ( !grep { $_ eq $default } @PRESETS, "off" );
    foreach my $name ( sort(keys(%chosen)) ) {
        die("\$Conf{GDriveExportFormat} has an unknown entry '$name'.  Use " . _list("*", sort(keys(%DOCUMENT))) . "\n")
          if ( !$DOCUMENT{$name} );
    }

    my %storage;
    foreach my $name ( sort(keys(%DOCUMENT)) ) {
        my $document = $DOCUMENT{$name};
        my $choice   = $chosen{$name} // $default;
        my $ext      = $document->{presets}{$choice} // $choice;
        next if ( $ext eq "off" );
        my @valid = (@{$document->{restorable}}, @{$document->{other}});
        die(    "\$Conf{GDriveExportFormat} for '$name' must be "
              . _list(@PRESETS, "off", grep { $_ ne "pdf" } @valid)
              . ", not '$ext'\n")
          if ( !grep { $_ eq $ext } @valid );
        $storage{GOOGLE_TYPE . $document->{type}} = {
            kind       => "export",
            ext        => $ext,
            mimeType   => $MIME{$ext},
            restorable => scalar(grep { $_ eq $ext } @{$document->{restorable}}) ? 1 : 0,
        };
    }
    $storage{+FOLDER_TYPE}   = {kind => "dir"};
    $storage{+SHORTCUT_TYPE} = {kind => "link"};
    return bless {storage => \%storage}, $class;
}

#
# Return how an item of this MIME type is stored.  {kind} is one of:
#
#   dir      a folder
#   link     a shortcut, stored as a symbolic link
#   file     an ordinary file, stored as it is
#   export   a Google document; {ext}, {mimeType} and {restorable} say how
#   address  an item without content; a file with its web address is stored,
#            and {ext} is "url"
#
sub storage
{
    my($formats, $mimeType) = @_;

    return $formats->{storage}{$mimeType} if ( $formats->{storage}{$mimeType} );
    return {kind => "address", ext => "url"} if ( index($mimeType, GOOGLE_TYPE) == 0 );
    return {kind => "file"};
}

#
# Return a list in words: "a, b or c"
#
sub _list
{
    my(@words) = @_;
    my $last = pop(@words);

    return join(", ", @words) . " or $last";
}

1;
