package CNVRunner;
use base qw(Runner);
use strict;
use warnings;
use Cwd qw(abs_path);
use POSIX qw(ceil isfinite);

# Read user-supplied text by content, accepting both gzip and plain files.
# Callers must close the handle and check the decompressor's exit status.
sub open_text
{
    my ($self,$file) = @_;
    $self->throw("Cannot read $file: $!") unless -r $file;
    open(my $fh,'-|','gzip','-cdf','--',$file) or $self->throw("gzip -cdf $file: $!");
    return $fh;
}

# Shared commands for both run-cnv-depth and the individual callers. Keep read
# filtering and profile formats here so cached and directly computed depths agree.
# Command builders leave staging, scheduling and validation to the caller.
# The preparation methods below also publish their .part files on success.
# Format conventions below:
#   beg0,end0: 0-based, end exclusive; beg1,end1: 1-based, end inclusive
#   awk input: whitespace-separated, numeric values; no headers/blank rows unless shown
sub bedcov_command
{
    my ($self,$regions,$bam,%options) = @_;
    my $counts = $options{count_reads} ? ' -c' : '';
    # samtools' default flag filter excludes unmapped, secondary, QC-fail and
    # duplicate reads. All callers additionally require MAPQ >= 30.
    # Append coverage to BED fields, for one alignment
    #   input:
    #       chr1  100  110  bait1          # chr,beg0,end0,[annotations]
    #   output (with -c):
    #       chr1  100  110  bait1  250  3  # BED fields,depth_sum,nReads
    #   without -c: omit nReads; depth_sum = sum of per-base depths
    return "$$self{samtools} bedcov$counts -Q 30 --reference $$self{fa_ref} $regions $bam";
}

sub exomedepth_table
{
    my ($self) = @_;
    # Extract ExomeDepth read counts (preserve row order)
    #   input (bedcov -c):
    #       chr1  100  110  bait1  250  3  # BED fields,depth_sum,nReads
    #   output (headerless TSV):
    #       chr1  100  110  3              # chr,beg0,end0,nReads
    #   assumes: one alignment; nReads is $NF, annotations optional
    return q[awk 'BEGIN {OFS="\t"} {print $1,$2,$3,$NF}'];
}

# Format CoNVex depth (preserve row order)
#   input (bedcov -c):
#       chr1  100  110  bait1  250  3  # chr,beg0,end0,[annotations],depth_sum,nReads
#   output (headerless TSV):
#       1     100  110  3  25.00      # chr,beg0,end0,nReads,avgDepth
#   avgDepth: depth_sum/(end0-beg0), %.2f; 0 for nonpositive lengths
#   chromosomes: strip chr (any case); keep ^[0-9XY]+$ (character whitelist)
#   assumes: one alignment; fail if retained nReads sum to 0
sub convex_table
{
    my ($self) = @_;
    return q[awk '
        BEGIN { OFS="\t" }
        {
            sub(/^[Cc][Hh][Rr]/,"",$1);
            if ($1 !~ /^[0-9XY]+$/) next;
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

# Format GATK DepthOfCoverage interval summary for XHMM (sample S)
#   input:
#       chr1  100  110  250  # chr,beg0,end0,depth_sum; later fields ignored
#   output (TSV with header):
#       Target        total_coverage  average_coverage  S_total_cvg  S_mean_cvg
#       chr1:101-110  250             25.00             250          25.00
#   Target: chr:beg1-end1; single base: chr:pos1; input row order preserved
#   mean: depth_sum/(end0-beg0), %.2f; 0 for nonpositive lengths
#   assumes: depth_sum in $4; XHMM uses Target and S_mean_cvg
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
    $self->cmd($self->bed_to_interval_list_command($$self{baits},"$outfile.part"),java_err_file=>"$outfile.java_log");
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
    my $line = `gzip -cdf $$self{fa_ref} | head -1`;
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

sub validate_clamms_isize
{
    my ($self) = @_;
    my $value = $$self{isize};
    if ( !defined($value) || ref($value) || ($value ne 'auto' && $value!~/^[1-9]\d*$/) )
    {
        $self->throw("CLAMMS isize must be 'auto' or a positive integer");
    }
}

sub read_clamms_isize
{
    my ($self,$file) = @_;
    open(my $fh,'<',$file) or $self->throw("Cannot read CLAMMS insert size: $file: $!");
    my @values = grep { !/^\s*(?:#|$)/ } <$fh>;
    close($fh) or $self->throw("close failed: $file: $!");
    chomp(@values);
    $self->throw("Invalid saved CLAMMS insert size: $file") unless @values==1 && $values[0]=~/^[1-9]\d*$/;
    return 0+$values[0];
}

# Resolve one shared GC annotation span per compatible library cohort. The 4/3
# margin is a heuristic following the upstream example of 200 bp for a 150 bp mean.
# A caller using depth_dir must retain the collector's choice, even for a subset.
sub resolve_clamms_isize
{
    my ($self,$file,$stats,$source) = @_;
    $self->validate_clamms_isize();
    my $value = $$self{isize};
    my $method = 'configured';
    if ( defined($source) && -e $source )
    {
        my $saved = $self->read_clamms_isize($source);
        $self->throw("CLAMMS isize $value differs from pre-computed profiles ($saved): $source") if $value ne 'auto' && $value!=$saved;
        ($value,$method) = ($saved,"depth profiles: $source");
    }
    elsif ( $value eq 'auto' )
    {
        $self->throw("No saved CLAMMS insert size in $source; specify the numeric isize used for these legacy profiles, or regenerate them") if defined($source);
        my @means;
        for my $path (@$stats)
        {
            open(my $fh,'<',$path) or $self->throw("Cannot read insert-size statistics: $path: $!");
            my $mean;
            while (my $line=<$fh>)
            {
                if ( $line=~/^SN\tinsert size average:\s+(\S+)/ ) { $mean = $1; last; }
            }
            close($fh) or $self->throw("close failed: $path: $!");
            $self->throw("No usable paired-end insert size in $path; specify a numeric isize")
                unless defined($mean) && $mean=~/^(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][+-]?\d+)?$/ && isfinite(0+$mean) && $mean>0;
            push @means,0+$mean;
        }
        $self->throw('Cannot estimate CLAMMS insert size without samples; specify a numeric isize') unless @means;
        @means = sort {$a<=>$b} @means;
        my $median = @means%2 ? $means[int(@means/2)] : ($means[@means/2-1]+$means[@means/2])/2;
        $value = ceil($median*4/3);
        $method = 'auto: ceil(4/3 * median(sample mean insert size))';
    }
    if ( -e $file )
    {
        my $saved = $self->read_clamms_isize($file);
        $self->throw("CLAMMS insert size changed ($saved to $value); use a new output directory: $file") if $saved!=$value;
    }
    else
    {
        # Existing annotations/profiles may have used the old default of 200.
        $self->throw("Existing CLAMMS windows have no saved insert size; specify their numeric isize or use a new output directory")
            if $$self{isize} eq 'auto' && -e "$$self{wins}.bedcov";
        open(my $fh,'>',"$file.part") or $self->throw("$file.part: $!");
        print $fh "# $method\n$value\n";
        close($fh) or $self->throw("close failed: $file.part: $!");
        rename("$file.part",$file) or $self->throw("rename $file.part $file: $!");
    }
    $$self{isize} = 0+$value;
    return $$self{isize};
}

# Calling coordinates do not depend on the span used later for GC annotation.
sub clamms_window_coords
{
    my ($self,$outfile,$baits) = @_;
    $self->cmd(qq[awk -f $$self{clamms_dir}/split_targets_into_windows.awk $baits | cut -f1-3 > $outfile.part]);
    $self->throw("No CLAMMS calling windows: $outfile.part") unless -s "$outfile.part";
    rename("$outfile.part",$outfile) or $self->throw("rename $outfile.part $outfile: $!");
}

sub normalize_clamms_profile
{
    my ($self,$outfile,$raw,$windows) = @_;
    $self->cmd(qq[gzip -cd $raw > $outfile.raw]);
    $self->cmd($self->normalize_clamms_command("$outfile.raw",$windows,"$outfile.part"));
    unlink("$outfile.raw");
    rename("$outfile.part",$outfile) or $self->throw("rename $outfile.part $outfile: $!");
}

sub annotate_clamms_windows
{
    my ($self,$outfile,$baits,$mappability,$regions,$windows) = @_;
    $self->throw('Resolve the CLAMMS insert size before annotating windows')
        unless defined($$self{isize}) && $$self{isize}=~/^[1-9]\d*$/;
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
