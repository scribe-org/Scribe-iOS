# Run this script to update the Scribe-i18n keys and related files in the project to the latest main.
# macOS: ./update_to_latest_scribe_i18n.sh
# Linux: ./update_to_latest_scribe_i18n.sh
# Windows: Run the command below.
cd Scribe/i18n
git pull origin main
cd ../..
