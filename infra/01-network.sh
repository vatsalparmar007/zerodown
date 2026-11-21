#!/usr/bin/env bash
# VPC with one public and one private subnet, an internet gateway and route tables.
# Safe to re-run: every step looks for the resource by its Name tag before creating it.
source "$(dirname "$0")/config.sh"

# --- VPC ---
VPC=$(vpc_id)
if [[ -z "$VPC" ]]; then
  VPC=$(aws ec2 create-vpc --cidr-block "$VPC_CIDR" \
    --tag-specifications "$(tags vpc "${PROJECT}-vpc")" \
    --query 'Vpc.VpcId' --output text)
  aws ec2 wait vpc-available --vpc-ids "$VPC"
  log "Created VPC $VPC ($VPC_CIDR)"
else
  log "VPC exists: $VPC"
fi
# Gives instances public DNS names like ec2-13-233-1-2.ap-south-1.compute.amazonaws.com
aws ec2 modify-vpc-attribute --vpc-id "$VPC" --enable-dns-hostnames '{"Value":true}'

# --- Subnets ---
ensure_subnet() { # $1 = public | private, $2 = CIDR. Prints the subnet ID.
  local id
  id=$(subnet_id "$1")
  if [[ -z "$id" ]]; then
    id=$(aws ec2 create-subnet --vpc-id "$VPC" --cidr-block "$2" --availability-zone "$AZ" \
      --tag-specifications "$(tags subnet "${PROJECT}-$1-subnet")" \
      --query 'Subnet.SubnetId' --output text)
    log "Created $1 subnet $id ($2)"
  else
    log "$1 subnet exists: $id"
  fi
  echo "$id"
}
PUB=$(ensure_subnet public "$PUBLIC_SUBNET_CIDR")
PRIV=$(ensure_subnet private "$PRIVATE_SUBNET_CIDR")
# Instances launched in the public subnet get a public IP automatically.
aws ec2 modify-subnet-attribute --subnet-id "$PUB" --map-public-ip-on-launch

# --- Internet gateway: the VPC's door to the internet ---
IGW=$(igw_id)
if [[ -z "$IGW" ]]; then
  IGW=$(aws ec2 create-internet-gateway \
    --tag-specifications "$(tags internet-gateway "${PROJECT}-igw")" \
    --query 'InternetGateway.InternetGatewayId' --output text)
  log "Created internet gateway $IGW"
fi
ATTACHED=$(aws ec2 describe-internet-gateways --internet-gateway-ids "$IGW" \
  --query 'InternetGateways[0].Attachments[0].VpcId' --output text | clean)
if [[ -z "$ATTACHED" ]]; then
  aws ec2 attach-internet-gateway --internet-gateway-id "$IGW" --vpc-id "$VPC"
  log "Attached $IGW to $VPC"
fi

# --- Route tables ---
ensure_rtb() { # $1 = public | private, $2 = subnet ID. Prints the route table ID.
  local id assoc
  id=$(rtb_id "$1")
  if [[ -z "$id" ]]; then
    id=$(aws ec2 create-route-table --vpc-id "$VPC" \
      --tag-specifications "$(tags route-table "${PROJECT}-$1-rt")" \
      --query 'RouteTable.RouteTableId' --output text)
    log "Created $1 route table $id"
  fi
  assoc=$(aws ec2 describe-route-tables --route-table-ids "$id" \
    --query "RouteTables[0].Associations[?SubnetId=='$2'].RouteTableAssociationId" \
    --output text | clean)
  if [[ -z "$assoc" ]]; then
    aws ec2 associate-route-table --route-table-id "$id" --subnet-id "$2" >/dev/null
    log "Associated $1 route table with $2"
  fi
  echo "$id"
}
PUB_RTB=$(ensure_rtb public "$PUB")
# Private route table only has the built-in "local" route (10.0.0.0/16 inside the VPC).
# No NAT gateway on purpose: it costs ~$35/month. See decisions.md #5.
PRIV_RTB=$(ensure_rtb private "$PRIV")

# The one route that makes the public subnet "public": all other traffic -> IGW.
DEFAULT_ROUTE=$(aws ec2 describe-route-tables --route-table-ids "$PUB_RTB" \
  --query "RouteTables[0].Routes[?DestinationCidrBlock=='0.0.0.0/0'].GatewayId" \
  --output text | clean)
if [[ -z "$DEFAULT_ROUTE" ]]; then
  aws ec2 create-route --route-table-id "$PUB_RTB" \
    --destination-cidr-block 0.0.0.0/0 --gateway-id "$IGW" >/dev/null
  log "Added route 0.0.0.0/0 -> $IGW"
fi

# --- S3 gateway endpoint (free) ---
# Adds a route so traffic to S3 in this region stays on the AWS network instead of going out
# through the internet gateway. Backups to S3 work from the private subnet too, with no NAT.
S3_EP=$(s3_endpoint_id)
if [[ -z "$S3_EP" ]]; then
  S3_EP=$(aws ec2 create-vpc-endpoint --vpc-id "$VPC" --vpc-endpoint-type Gateway \
    --service-name "com.amazonaws.${REGION}.s3" --route-table-ids "$PUB_RTB" "$PRIV_RTB" \
    --tag-specifications "$(tags vpc-endpoint "${PROJECT}-s3-endpoint")" \
    --query 'VpcEndpoint.VpcEndpointId' --output text)
  log "Created S3 gateway endpoint $S3_EP (public + private route tables)"
else
  log "S3 gateway endpoint exists: $S3_EP"
fi

log "Network ready: vpc=$VPC public=$PUB private=$PRIV s3-endpoint=$S3_EP"
