package CNVRunner;
use base qw(Runner);
use strict;
use warnings;
use Cwd qw(abs_path);

sub stage_alignment
{
    my ($self,$outfile,$aln) = @_;
    if ( -e $aln or !defined($$self{iget}) ) { return $aln; }
    if ( !($aln =~ /\.(bam|cram)$/i) ) { $self->throw("Expected a BAM or CRAM file: $aln"); }
    my $suffix = lc($1);
    my $bam = "$outfile.$suffix";
    # By default use the node's local $TMPDIR so that the alignments do not take space in the output
    # directory, the alignment is removed by clean_alignment as soon as it is no longer needed
    my $stage_dir = defined($$self{stage_dir}) ? $$self{stage_dir} : (defined($ENV{TMPDIR}) && $ENV{TMPDIR} ne '' ? '$TMPDIR' : undef);
    if ( defined($stage_dir) )
    {
        # Expand variables such as $TMPDIR on the compute node, not where the pipeline was launched
        my $dir = $stage_dir;
        $dir =~ s/\$\{?(\w+)\}?/exists($ENV{$1}) ? $ENV{$1} : $self->throw("The variable \$$1 is not set: $stage_dir")/ge;
        if ( !($outfile=~m{([^/]+)$}) ) { $self->throw("Could not parse the file name: $outfile"); }
        $self->cmd(qq[mkdir -p $dir]);
        $bam = "$dir/$1.$$.$suffix";    # the pid in case $TMPDIR is shared by several jobs
    }
    my $index = $suffix eq 'cram' ? 'crai' : 'bai';
    $self->cmd(qq[command -v $$self{iget} >/dev/null]);
    $self->cmd(qq[$$self{iget} -f $aln $bam.part && mv $bam.part $bam]);
    # An index may not be stored in iRODS; build one if retrieval fails.
    unlink("$bam.$index");
    $self->cmd(qq[$$self{iget} -f $aln.$index $bam.$index.part && mv $bam.$index.part $bam.$index],exit_on_error=>0);
    if ( !-e "$bam.$index" )
    {
        unlink("$bam.$index.part");
        $self->cmd(qq[$$self{samtools} index $bam]);
    }
    return $bam;
}

sub clean_alignment
{
    my ($self,$bam,$aln) = @_;
    if ( $bam eq $aln ) { return; }
    unlink($bam);
    unlink("$bam.crai");
    unlink("$bam.bai");
}

# Pre-computed depth profiles created by run-cnv-depth. The pipeline checks that the profiles
# were generated for the same regions as its own and returns 1 if they can be used.
#   - name      .. pipeline name, a subdirectory of depth_dir
#   - regions   .. regions file created by the pipeline
#   - dregions  .. the corresponding file in depth_dir/name, created by run-cnv-depth
#
sub init_depth_dir
{
    my ($self,$name,$regions,$dregions) = @_;
    if ( !defined($$self{depth_dir}) ) { return 0; }
    my $dir = "$$self{depth_dir}/$name";
    if ( !-e "$dir/$dregions" ) { $self->throw("No pre-computed $name profiles in $$self{depth_dir}, run `run-cnv-depth -p $name`\n"); }
    if ( !$self->same_regions($regions,"$dir/$dregions") )
    {
        $self->throw("The pre-computed profiles were created for different regions: $regions vs $dir/$dregions\n");
    }
    $$self{_depth_dir_aln} = {};
    open(my $fh,'<',"$$self{depth_dir}/samples.txt") or $self->throw("$$self{depth_dir}/samples.txt: $!");
    while (my $line=<$fh>)
    {
        chomp($line);
        my ($bname,$aln) = split(/\t/,$line);
        $$self{_depth_dir_aln}{$bname} = $aln;
    }
    close($fh) or $self->throw("close failed: $$self{depth_dir}/samples.txt");
    $$self{_depth_dir_name} = $name;
    return 1;
}

# Compare two region files ignoring the interval_list headers
sub same_regions
{
    my ($self,$afile,$bfile) = @_;
    open(my $afh,"zless $afile |") or $self->throw("zless $afile: $!");
    open(my $bfh,"zless $bfile |") or $self->throw("zless $bfile: $!");
    my $same = 1;
    while (1)
    {
        my $aline;
        my $bline;
        while ( defined($aline=<$afh>) && $aline=~/^\@/ ) {}
        while ( defined($bline=<$bfh>) && $bline=~/^\@/ ) {}
        if ( !defined($aline) && !defined($bline) ) { last; }
        if ( !defined($aline) or !defined($bline) or $aline ne $bline ) { $same = 0; last; }
    }
    close($afh);
    close($bfh);
    return $same;
}

# Symlink the pre-computed profile $src (relative to depth_dir/name) to $dst. If not available,
# the pipeline computes the profile itself.
sub link_depth
{
    my ($self,$dst,$src,$job) = @_;
    if ( !defined($$self{depth_dir}) or -e $dst or -l $dst ) { return; }
    $src = "$$self{depth_dir}/$$self{_depth_dir_name}/$src";
    if ( !-e $src ) { return; }
    my $aln = $$self{_depth_dir_aln}{$$job{bname}};
    if ( !defined($aln) or $aln ne $$job{aln} ) { $self->throw("The pre-computed profile $src was created from a different alignment: ".(defined $aln ? $aln : '')." vs $$job{aln}\n"); }
    if ( $dst=~m{^(.*)/[^/]+$} ) { $self->cmd(qq[mkdir -p $1]); }
    symlink(abs_path($src),$dst) or $self->throw("symlink $src $dst: $!");
}

1;
