#!/usr/bin/perl
#
# Tests of BackupPC::Xfer::GDrive::Formats.
#
# Run from the project folder:  prove -l t/formats.t
#
# Copyright (C) 2026  Jeff Kosowsky
# License: GNU General Public License, version 3 or later.  See LICENSE.
#
use strict;
use warnings;
use Test::More;
use BackupPC::Xfer::GDrive::Formats;

my $CLASS = "BackupPC::Xfer::GDrive::Formats";
my @TYPES = qw(document spreadsheet presentation drawing script vid);

sub formats { return $CLASS->new({GDriveExportFormat => $_[0]}) }

sub extensions
{
    my($formats) = @_;
    return join(" ", map { $formats->storage("application/vnd.google-apps.$_")->{ext} } @TYPES);
}

is(extensions(formats(undef)),          "docx xlsx pptx svg json mp4", "default");
is(extensions(formats("office")),       "docx xlsx pptx svg json mp4", "office");
is(extensions(formats("opendocument")), "odt ods odp svg json mp4",    "opendocument");
is(extensions(formats("pdf")),          "pdf pdf pdf pdf json mp4",    "pdf");
is(extensions(formats("off")),          "url url url url url url",     "off: web addresses");
is(extensions(formats({slides => "pdf"})), "docx xlsx pdf svg json mp4", "an exception");
is(extensions(formats({"*" => "off", docs => "md", sheets => "opendocument"})), "md ods url url url url", "a default");

my $formats = formats("office");
is_deeply($formats->storage("application/vnd.google-apps.folder"),   {kind => "dir"},  "folder");
is_deeply($formats->storage("application/vnd.google-apps.shortcut"), {kind => "link"}, "shortcut");
is_deeply($formats->storage($_), {kind => "file"}, "ordinary file: $_")
  foreach ( "application/pdf", "application/vnd.openxmlformats-officedocument.wordprocessingml.document", "" );
is_deeply($formats->storage("application/vnd.google-apps.$_"), {kind => "address", ext => "url"}, "no content: $_")
  foreach ( qw(form site map drive-sdk.123 something-new) );

is($formats->storage("application/vnd.google-apps.document")->{restorable},        1, "docx can be restored");
is(formats("pdf")->storage("application/vnd.google-apps.document")->{restorable},  0, "pdf cannot");
is($formats->storage("application/vnd.google-apps.drawing")->{restorable},         0, "a drawing cannot");

foreach my $bad (
    ["word",            qr/must be office, opendocument, pdf or off for '\*', not 'word'/],
    [{"*" => "docx"},   qr/for '\*', not 'docx'/],
    [{doc => "pdf"},    qr/unknown entry 'doc'.*docs/],
    [{docs => "xlsx"},  qr/'docs' must be office, .*docx.* not 'xlsx'/],
    [{sheets => ""},    qr/'sheets' must be/],
  ) {
    ok(!eval { formats($bad->[0]); 1 }, "refused");
    like($@, $bad->[1], "message");
}
done_testing();
