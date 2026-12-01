package CNVRunner;
use base qw(Runner);
use strict;
use warnings;
use Cwd qw(abs_path);

# Shared commands for both run-cnv-depth and the individual callers. Keep read
# filtering and profile formats here so cached and directly computed depths agree.
# Command builders leave staging, scheduling and validation to the caller.
# The preparation methods below also publish their .part files on success.
sub bedcov_command
{
    my ($self,$regions,$bam,%options) = @_;
    my $counts = $options{count_reads} ? ' -c' : '';
    # samtools' default flag filter excludes unmapped, secondary, QC-fail and
    # duplicate reads. All callers additionally require MAPQ >= 30.
    return "$$self{samtools} bedcov$counts -Q 30 --reference $$self{fa_ref} $regions $bam";
}

sub exomedepth_table
{
    my ($self) = @_;
    # The last column of bedcov -c is the read count, rather than the depth sum.
    return q[awk 'BEGIN {OFS="\t"} {print $1,$2,$3,$NF}'];
}

# bedcov -c produces depth_sum and read_count as its last two columns.
# CoNVex uses unprefixed chromosome names and mean depth rounded to two decimals.
sub convex_table
{
    my ($self) = @_;
    return q[awk '
        BEGIN { OFS="\t" }
        {
            sub(/^[Cc][Hh][Rr]/,"",$1);
            if ($1 !~ /^[0-9XYMT]+$/) next;
            length_bp = $3-$2;
            total_reads += $NF;
            mean_depth = length_bp>0 ? $(NF-1)/length_bp : 0;
            printf "%s\t%d\t%d\t%d\t%.2f\n",$1,$2,$3,$NF,mean_depth;
        }
        END {
            if (!total_reads) {
                print "No reads found" > "/dev/stderr";
                exit 1;
            }
        }
    '];
}

# Convert chr,beg,end,depth_sum into GATK DepthOfCoverage's interval summary.
# XHMM consumes the Target and SAMPLE_mean_cvg columns. BED starts are 0-based;
# Target uses 1-based inclusive coordinates, with a special form for single bases.
sub xhmm_table
{
    my ($self,$sample) = @_;
    return qq[awk -v smpl='$sample' ] . q['
        BEGIN {
            OFS="\t";
            print "Target","total_coverage","average_coverage",smpl"_total_cvg",smpl"_mean_cvg";
        }
        {
            length_bp = $3-$2;
            target = $1":"($2+1);
            if (length_bp>1) target = target"-"$3;
            mean_depth = sprintf("%.2f",length_bp>0 ? $4/length_bp : 0);
            print target,$4,mean_depth,$4,mean_depth;
        }
    '];
}

sub bed_to_interval_list_command
{
    my ($self,$baits,$outfile) = @_;
    my $picard = $$self{picard} || $$self{gatk};
    return "$picard BedToIntervalList -I $baits -SD $$self{fa_ref} -O $outfile";
}

sub make_interval_list
{
    my ($self,$outfile) = @_;
    $self->cmd($self->bed_to_interval_list_command($$self{baits},"$outfile.part"));
    rename("$outfile.part",$outfile) or $self->throw("rename $outfile.part $outfile: $!");
}

sub options
{
    my ($self,$tool) = @_;
    my $options = $$self{tool_options}{$tool} || '';
    if ( ref($options) ) { $self->throw("tool_options/$tool must be a command line string"); }
    return $options;
}

sub gatk_preprocess_command
{
    my ($self,$intervals,$outfile) = @_;
    my $extra = $self->options('PreprocessIntervals');
    $extra .= " -XL $$self{exclude_intervals}" if defined($$self{exclude_intervals});
    return "$$self{gatk} PreprocessIntervals -R $$self{fa_ref} -L $intervals --bin-length 0 --padding $$self{padding} -imr OVERLAPPING_ONLY $extra -O $outfile";
}

sub gatk_counts_command
{
    my ($self,$intervals,$bam,$outfile) = @_;
    my $extra = $self->options('CollectReadCounts');
    return "$$self{gatk} CollectReadCounts -R $$self{fa_ref} -L $intervals -imr OVERLAPPING_ONLY -I $bam --format TSV $extra -O $outfile";
}

sub hs_metrics_command
{
    my ($self,$intervals,$bam,$outfile) = @_;
    my $picard = $$self{picard} || $$self{gatk};
    return "$picard CollectHsMetrics -VALIDATION_STRINGENCY SILENT -R $$self{fa_ref} -I $bam -O $outfile -BI $intervals -TI $intervals";
}

sub alignment_stats_command
{
    my ($self,$bam,$outfile) = @_;
    return "$$self{samtools} stats --reference $$self{fa_ref} $bam > $outfile";
}

sub normalize_clamms_command
{
    my ($self,$raw,$windows,$outfile) = @_;
    return "$$self{clamms_dir}/normalize_coverage $raw $windows | sed 's,^chr,,' > $outfile";
}

sub ref_chr_prefix
{
    my ($self) = @_;
    if ( !-r $$self{fa_ref} ) { $self->throw("Cannot read reference: $$self{fa_ref}"); }
    my $line = `zless $$self{fa_ref} | head -1`;
    if ( !defined($line) or $line !~ /^>/ ) { $self->throw("Expected a FASTA header in $$self{fa_ref}"); }
    return $line=~/^>(chr)/i ? $1 : '';
}

# Match the reference's chromosome naming without changing the bait order.
sub make_baits
{
    my ($self,$outfile) = @_;
    my $prefix = $self->ref_chr_prefix();
    $self->cmd(qq[zless $$self{baits} | sed 's,^chr,,i; s,^,$prefix,' > $outfile.part]);
    rename("$outfile.part",$outfile) or $self->throw("rename $outfile.part $outfile: $!");
}

sub make_convex_regions
{
    my ($self,$outfile) = @_;
    $self->cmd(qq[zless $$self{baits} | sed 's,^chr,,i' > $outfile.part]);
    rename("$outfile.part",$outfile) or $self->throw("rename $outfile.part $outfile: $!");
}

# CLAMMS resources must share the reference's chr naming and chromosome order.
sub clamms_chr_naming
{
    my ($self,$src,$dst) = @_;
    if ( $self->is_finished($dst) ) { return $dst; }
    my $ref_has_chr = $self->ref_chr_prefix() ne '' ? 1 : 0;
    my $line = `zless $src | head -1`;
    my $has_chr = $line=~/^chr/i ? 1 : 0;
    my $expr = '';
    if ( $ref_has_chr != $has_chr )
    {
        $expr = $ref_has_chr ? 's,^,chr,' : 's,^chr,,';
        $expr = qq[ | sed '$expr' ];
    }
    $self->cmd(qq[zless $src $expr | sort -k1,1d -k2,2n -k3,3n > $dst.part && mv $dst.part $dst]);
    return $dst;
}

sub annotate_clamms_windows
{
    my ($self,$outfile,$baits,$mappability,$regions,$windows) = @_;
    $self->cmd(qq[/bin/bash -o pipefail $$self{clamms_dir}/annotate_windows.sh $baits $$self{fa_ref} $mappability $$self{isize} $regions > $outfile.part]);
    if ( !-s "$outfile.part" ) { $self->throw("Window annotation produced no windows: $outfile.part"); }
    # Preserve reference naming for bedcov; CLAMMS uses unprefixed names.
    $self->cmd(qq[sed 's,chr,,g' $outfile.part > $windows.part]);
    rename("$windows.part",$windows) or $self->throw("rename $windows.part $windows: $!");
    rename("$outfile.part",$outfile) or $self->throw("rename $outfile.part $outfile: $!");
}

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
