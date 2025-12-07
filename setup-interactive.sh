#!/usr/bin/env bash
set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Colors
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
NC='\033[0m'

print_header() {
    echo -e "${BLUE}=================================${NC}"
    echo -e "${BLUE}  🌍 Multi-Cloud Setup Wizard${NC}"
    echo -e "${BLUE}=================================${NC}"
    echo ""
}

print_header

# --- Deployment Type ---
echo -e "${CYAN}Select deployment type:${NC}"
echo "1) Standard instances (AWS/GCP separate)"
echo "2) K3s cluster (multi-cloud Kubernetes)"
echo "3) Both (instances + K3s)"
read -p "Enter choice [1-3]: " deploy_type

# --- Provider Selection ---
echo ""
echo -e "${CYAN}Select cloud provider(s):${NC}"
echo "1) AWS only"
echo "2) GCP only"
echo "3) Both AWS and GCP"
read -p "Enter choice [1-3]: " provider_choice

case $provider_choice in
  1) DEPLOY_AWS=true; DEPLOY_GCP=false;;
  2) DEPLOY_AWS=false; DEPLOY_GCP=true;;
  3) DEPLOY_AWS=true; DEPLOY_GCP=true;;
  *) echo -e "${RED}Invalid choice${NC}"; exit 1;;
esac

# --- AWS Configuration ---
if [ "$DEPLOY_AWS" = true ]; then
    echo ""
    echo -e "${GREEN}=== AWS Configuration ===${NC}"
    
    # Region
    echo -e "${CYAN}Available AWS regions:${NC}"
    echo "1) eu-west-1 (Ireland)"
    echo "2) us-east-1 (N. Virginia)"
    echo "3) us-west-2 (Oregon)"
    echo "4) ap-southeast-1 (Singapore)"
    read -p "Select region [1-4]: " aws_region_choice
    
    case $aws_region_choice in
        1) AWS_REGION="eu-west-1";;
        2) AWS_REGION="us-east-1";;
        3) AWS_REGION="us-west-2";;
        4) AWS_REGION="ap-southeast-1";;
        *) AWS_REGION="eu-west-1";;
    esac
    
    # AMI Selection
    echo ""
    echo -e "${CYAN}Fetching Debian AMIs for $AWS_REGION...${NC}"
    AWS_AMIS=$(aws ec2 describe-images \
        --region $AWS_REGION \
        --owners 136693071363 \
        --filters "Name=name,Values=debian-12-amd64-*" \
        --query 'Images | sort_by(@, &CreationDate) | [-5:] | [*].[ImageId,Name,CreationDate]' \
        --output text)
    
    echo "$AWS_AMIS" | nl
    read -p "Select AMI [1-5] or enter custom AMI ID: " ami_choice
    
    if [[ "$ami_choice" =~ ^ami- ]]; then
        AWS_AMI="$ami_choice"
    else
        AWS_AMI=$(echo "$AWS_AMIS" | sed -n "${ami_choice}p" | awk '{print $1}')
    fi
    
    # Instance Type
    echo ""
    echo -e "${CYAN}AWS Instance Types:${NC}"
    echo "1) t2.micro (1 vCPU, 1GB RAM) - Free tier"
    echo "2) t3.micro (2 vCPU, 1GB RAM) - Free tier"
    echo "3) t3.small (2 vCPU, 2GB RAM) - Recommended for K3s"
    echo "4) t3.medium (2 vCPU, 4GB RAM)"
    read -p "Select instance type [1-4]: " aws_type_choice
    
    case $aws_type_choice in
        1) AWS_INSTANCE_TYPE="t2.micro";;
        2) AWS_INSTANCE_TYPE="t3.micro";;
        3) AWS_INSTANCE_TYPE="t3.small";;
        4) AWS_INSTANCE_TYPE="t3.medium";;
        *) AWS_INSTANCE_TYPE="t3.small";;
    esac
    
    read -p "Number of AWS instances [1]: " AWS_COUNT
    AWS_COUNT=${AWS_COUNT:-1}
fi

# --- GCP Configuration ---
if [ "$DEPLOY_GCP" = true ]; then
    echo ""
    echo -e "${GREEN}=== GCP Configuration ===${NC}"
    
    # Check GCP credentials
    if [ -z "$GOOGLE_APPLICATION_CREDENTIALS" ]; then
        echo -e "${YELLOW}Warning: GOOGLE_APPLICATION_CREDENTIALS not set${NC}"
        read -p "Enter path to GCP service account key [~/gcp-terraform-key.json]: " gcp_key_path
        gcp_key_path=${gcp_key_path:-~/gcp-terraform-key.json}
        export GOOGLE_APPLICATION_CREDENTIALS="$gcp_key_path"
    fi
    
    # Project ID
    echo -e "${CYAN}GCP Projects:${NC}"
    gcloud projects list --format="table(projectId,name)"
    read -p "Enter GCP Project ID: " GCP_PROJECT
    
    # Region
    echo ""
    echo -e "${CYAN}GCP Regions:${NC}"
    echo "1) europe-west1 (Belgium)"
    echo "2) europe-west2 (London)"
    echo "3) us-central1 (Iowa)"
    echo "4) asia-southeast1 (Singapore)"
    read -p "Select region [1-4]: " gcp_region_choice
    
    case $gcp_region_choice in
        1) GCP_REGION="europe-west1"; GCP_ZONE="europe-west1-b";;
        2) GCP_REGION="europe-west2"; GCP_ZONE="europe-west2-b";;
        3) GCP_REGION="us-central1"; GCP_ZONE="us-central1-a";;
        4) GCP_REGION="asia-southeast1"; GCP_ZONE="asia-southeast1-b";;
        *) GCP_REGION="europe-west1"; GCP_ZONE="europe-west1-b";;
    esac
    
    # Image
    echo ""
    echo -e "${CYAN}GCP Images:${NC}"
    echo "1) debian-cloud/debian-12"
    echo "2) ubuntu-os-cloud/ubuntu-2404-lts-amd64"
    echo "3) Custom"
    read -p "Select image [1-3]: " gcp_image_choice
    
    case $gcp_image_choice in
        1) GCP_IMAGE="debian-cloud/debian-12";;
        2) GCP_IMAGE="ubuntu-os-cloud/ubuntu-2404-lts-amd64";;
        3) read -p "Enter custom image: " GCP_IMAGE;;
        *) GCP_IMAGE="debian-cloud/debian-12";;
    esac
    
    # Machine Type
    echo ""
    echo -e "${CYAN}GCP Machine Types:${NC}"
    echo "1) e2-micro (0.25-2 vCPU, 1GB RAM) - Free tier eligible"
    echo "2) e2-small (0.5-2 vCPU, 2GB RAM) - Recommended for K3s"
    echo "3) e2-medium (1-2 vCPU, 4GB RAM)"
    echo "4) n1-standard-1 (1 vCPU, 3.75GB RAM)"
    read -p "Select machine type [1-4]: " gcp_type_choice
    
    case $gcp_type_choice in
        1) GCP_MACHINE_TYPE="e2-micro";;
        2) GCP_MACHINE_TYPE="e2-small";;
        3) GCP_MACHINE_TYPE="e2-medium";;
        4) GCP_MACHINE_TYPE="n1-standard-1";;
        *) GCP_MACHINE_TYPE="e2-small";;
    esac
    
    read -p "Number of GCP instances [1]: " GCP_COUNT
    GCP_COUNT=${GCP_COUNT:-1}
fi

# --- General Configuration ---
echo ""
echo -e "${GREEN}=== General Configuration ===${NC}"
read -p "SSH username [daniel]: " SSH_USER
SSH_USER=${SSH_USER:-daniel}

read -p "Home directory [/home/daniel]: " HOME_DIR
HOME_DIR=${HOME_DIR:-/home/daniel}

read -p "Instance name prefix [isaac]: " NAME_PREFIX
NAME_PREFIX=${NAME_PREFIX:-isaac}

# --- K3s Configuration ---
if [ "$deploy_type" = "2" ] || [ "$deploy_type" = "3" ]; then
    echo ""
    echo -e "${GREEN}=== K3s Configuration ===${NC}"
    read -p "K3s version [v1.28.5+k3s1]: " K3S_VERSION
    K3S_VERSION=${K3S_VERSION:-v1.28.5+k3s1}
fi

# --- Write Configuration Files ---
echo ""
echo -e "${CYAN}Writing configuration files...${NC}"

# Standard instances
if [ "$deploy_type" = "1" ] || [ "$deploy_type" = "3" ]; then
    if [ "$DEPLOY_AWS" = true ]; then
        cat > "$SCRIPT_DIR/aws/terraform.tfvars" <<EOF
instance_count       = $AWS_COUNT
instance_name_prefix = "$NAME_PREFIX-aws"
ssh_user             = "$SSH_USER"
home_dir             = "$HOME_DIR"
aws_region           = "$AWS_REGION"
ami_id               = "$AWS_AMI"
instance_type        = "$AWS_INSTANCE_TYPE"
EOF
        echo -e "${GREEN}✓ AWS config written${NC}"
    fi
    
    if [ "$DEPLOY_GCP" = true ]; then
        cat > "$SCRIPT_DIR/gcp/terraform.tfvars" <<EOF
instance_count       = $GCP_COUNT
instance_name_prefix = "$NAME_PREFIX-gcp"
ssh_user             = "$SSH_USER"
home_dir             = "$HOME_DIR"
gcp_project_id       = "$GCP_PROJECT"
gcp_region           = "$GCP_REGION"
gcp_zone             = "$GCP_ZONE"
gcp_machine_type     = "$GCP_MACHINE_TYPE"
gcp_image            = "$GCP_IMAGE"
EOF
        echo -e "${GREEN}✓ GCP config written${NC}"
    fi
fi

# K3s cluster
if [ "$deploy_type" = "2" ] || [ "$deploy_type" = "3" ]; then
    cat > "$SCRIPT_DIR/k3s-cluster/terraform.tfvars" <<EOF
deploy_aws           = $DEPLOY_AWS
deploy_gcp           = $DEPLOY_GCP
k3s_version          = "$K3S_VERSION"
instance_name_prefix = "$NAME_PREFIX-k3s"
ssh_user             = "$SSH_USER"
home_dir             = "$HOME_DIR"

# AWS
aws_region        = "$AWS_REGION"
aws_ami_id        = "$AWS_AMI"
aws_instance_type = "$AWS_INSTANCE_TYPE"

# GCP
gcp_project_id    = "$GCP_PROJECT"
gcp_region        = "$GCP_REGION"
gcp_zone          = "$GCP_ZONE"
gcp_machine_type  = "$GCP_MACHINE_TYPE"
gcp_image         = "$GCP_IMAGE"
EOF
    echo -e "${GREEN}✓ K3s config written${NC}"
fi

# --- Summary ---
echo ""
echo -e "${BLUE}=================================${NC}"
echo -e "${BLUE}  📋 Configuration Summary${NC}"
echo -e "${BLUE}=================================${NC}"
echo ""

if [ "$DEPLOY_AWS" = true ]; then
    echo -e "${GREEN}AWS:${NC}"
    echo "  Region: $AWS_REGION"
    echo "  Instance Type: $AWS_INSTANCE_TYPE"
    echo "  Count: $AWS_COUNT"
    echo "  AMI: $AWS_AMI"
    echo ""
fi

if [ "$DEPLOY_GCP" = true ]; then
    echo -e "${GREEN}GCP:${NC}"
    echo "  Project: $GCP_PROJECT"
    echo "  Region: $GCP_REGION"
    echo "  Machine Type: $GCP_MACHINE_TYPE"
    echo "  Count: $GCP_COUNT"
    echo "  Image: $GCP_IMAGE"
    echo ""
fi

echo -e "${GREEN}General:${NC}"
echo "  SSH User: $SSH_USER"
echo "  Name Prefix: $NAME_PREFIX"
echo ""

# --- Deploy ---
echo -e "${YELLOW}Ready to deploy!${NC}"
echo ""
echo "Run deployment with:"
echo "  ./deploy.sh"
echo ""
read -p "🚀 Run deployment now? (y/n): " confirm

if [[ "$confirm" =~ ^[Yy]$ ]]; then
    echo ""
    echo -e "${CYAN}Choose deployment method:${NC}"
    echo "1) Use menu (./deploy.sh)"
    echo "2) Deploy now (Terraform directly)"
    echo "3) Exit (deploy manually later)"
    read -p "Enter choice [1-3]: " deploy_method
    
    case $deploy_method in
        1)
            ./deploy.sh
            ;;
        2)
            if [ "$deploy_type" = "1" ] || [ "$deploy_type" = "3" ]; then
                if [ "$DEPLOY_AWS" = true ]; then
                    echo -e "${GREEN}Deploying AWS...${NC}"
                    cd "$SCRIPT_DIR/aws"
                    terraform init && terraform apply -auto-approve
                    cd "$SCRIPT_DIR"
                fi
                
                if [ "$DEPLOY_GCP" = true ]; then
                    echo -e "${GREEN}Deploying GCP...${NC}"
                    cd "$SCRIPT_DIR/gcp"
                    terraform init && terraform apply -auto-approve
                    cd "$SCRIPT_DIR"
                fi
            fi
            
            if [ "$deploy_type" = "2" ] || [ "$deploy_type" = "3" ]; then
                echo -e "${GREEN}Deploying K3s cluster...${NC}"
                cd "$SCRIPT_DIR/k3s-cluster"
                terraform init && terraform apply -auto-approve
                cd "$SCRIPT_DIR"
            fi
            ;;
        3)
            echo -e "${YELLOW}Configuration saved.${NC}"
            echo ""
            echo "To deploy later:"
            [ "$DEPLOY_AWS" = true ] && echo "  cd aws && terraform apply"
            [ "$DEPLOY_GCP" = true ] && echo "  cd gcp && terraform apply"
            [ "$deploy_type" = "2" ] || [ "$deploy_type" = "3" ] && echo "  cd k3s-cluster && terraform apply"
            ;;
    esac
else
    echo -e "${CYAN}Configuration saved.${NC}"
    echo ""
    echo "To deploy:"
    echo "  ./deploy.sh          # Interactive menu"
    [ "$DEPLOY_AWS" = true ] && echo "  cd aws && terraform apply"
    [ "$DEPLOY_GCP" = true ] && echo "  cd gcp && terraform apply"
fi