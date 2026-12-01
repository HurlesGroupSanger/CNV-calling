This is a CNV pipeline for calling from exome data.

Suggested usage:

1. Install dependencies (this pipeline, vr-runner, CoNVex, samtools, annot-tsv), e.g. with
   ```
   wget -qO- \
   https://raw.githubusercontent.com/HurlesGroupSanger/cnv-calling/refs/heads/main/install.sh | bash -s install_dir

   # set the paths: either add to your profile or execute before running the pipelines below
   . install_dir/setenv.sh
   ```

2. Optionally, collect the depth profiles for all CNV callers in one step, so that:
   - each alignment is processed by a single job
   - when fetched from iRODS, it is fetched only once and deleted as soon as the profiles are collected
   - CLAMMS, CoNVex, ExomeDepth and XHMM use a single `samtools bedcov` pass with the same read
   filtering: unmapped, secondary, QC-fail and duplicate reads, reads with MAPQ<30 are
   excluded
   - GATK gCNV uses its own CollectReadCounts


   ```
   run-cnv-depth +sampleconf > run-cnv-depth.conf
   # edit run-cnv-depth.conf
   run-cnv-depth +config run-cnv-depth.conf -o out.depth -b ref/bam-sample-sex.txt -p clamms,convex,exomedepth,gatk,xhmm
   ```

3. Run the CNV callers.

   With `-d out.depth`, the callers use the pre-computed
   depth profiles. They check that the profiles were created for the same regions and
   alignments, and compute any missing profiles themselves.

   The file given by `-b` lists alignment, sample and sex, tab-separated. The sex is
   optional for run-xhmm and run-gatk-cnv.

   Runner defaults to an LSF cluster. Add `+local` to run serially without a
   scheduler, or `+js slurm` to use SLURM.

   ```
   # Create a config file, edit it, then run the pipeline
   run-clamms +sampleconf > run-clamms.conf
   # edit run-clamms.conf
   run-clamms +config run-clamms.conf -o out.clamms -b ref/bam-sample-sex.txt -d out.depth

   run-xhmm +sampleconf > run-xhmm.conf
   # edit run-xhmm.conf
   run-xhmm   +config run-xhmm.conf   -o out.xhmm   -b ref/bam-sample-sex.txt -d out.depth

   run-exomedepth +sampleconf > run-exomedepth.conf
   # edit run-exomedepth.conf
   run-exomedepth +config run-exomedepth.conf -o out.exomedepth -b ref/bam-sample-sex.txt -d out.depth

   run-convex +sampleconf > run-convex.conf
   # edit run-convex.conf
   run-convex +config run-convex.conf -o out.convex -b ref/bam-sample-sex.txt -d out.depth

   run-gatk-cnv +sampleconf > run-gatk-cnv.conf
   # edit run-gatk-cnv.conf
   run-gatk-cnv +config run-gatk-cnv.conf -o out.gatk -b ref/bam-sample-sex.txt -d out.depth
   ```
